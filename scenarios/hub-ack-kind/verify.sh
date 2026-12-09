#!/usr/bin/env bash
# hub-ack-kind: the 0.52.0 acknowledgment kind through PerfSentinelHub 0.27.0,
# from the daemon to the Hub's mirror, from the Hub's relay to the daemon, and
# into the Hub's detector precision.
#
# perf-sentinel 0.52.0 stores an optional `kind` on an ack (false_positive,
# intentional, other). Hub 0.27.0 mirrors it in source_acks.kind, serves it on
# GET /api/sources/{id}/acks, relays it on POST /api/sources/{id}/acks, refuses
# an unknown one with a 400, and counts the acks per finding type and kind on
# GET /api/detectors/precision, hiding the shares under 5 typed acks.
#
# Legs, one numbered step each, on an isolated daemon and Hub:
#
#   0. Pre-flight. Keys, images, emit_at.py, an isolated pair: the daemon with
#      acks on and its own ack key, the Hub polling it every 5 s with the read
#      key, holding the ack key as the source's ack credential, and trusting
#      the proxy identity header for the relay.
#   1. Three N+1 findings reach the daemon and the Hub holds all three.
#   2. (a) An ack posted to the daemon with kind false_positive is mirrored and
#      listed with that kind on GET /api/sources/{id}/acks.
#   3. (b) An ack relayed by the Hub with kind intentional answers 204, and the
#      daemon's own GET /api/acks lists it typed.
#   4. (c) The Hub refuses kind wontfix with a 400, and the daemon never sees
#      that signature.
#   5. (d) GET /api/detectors/precision counts n_plus_one_sql: 3 findings, 2
#      acked, 1 false_positive, 1 intentional, and with 2 typed acks it reads
#      shown false with every share null.
#
# The findings are synthetic, sent with tools/tracegen/emit_at.py as
# hub-correlations-push sends them: no shop endpoint reaches an isolated daemon.
#
# Re-runnable. Everything lives in the scenario's own namespace, which the trap
# deletes.

set -euo pipefail

SCENARIO="hub-ack-kind"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
LAB_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
EMIT="${LAB_ROOT}/tools/tracegen/emit_at.py"

NS="${OBS_NS:-observability}"
ISO_NS="${HUB_ACK_KIND_NS:-hub-ack-kind}"
ISO_HUB_PORT="${HUB_ACK_KIND_HUB_PORT:-18101}"
ISO_DAEMON_PORT="${HUB_ACK_KIND_DAEMON_PORT:-14354}"
SOURCE_ID="lab-ackkind-daemon"
ENVIRONMENT="lab"
FINDING_TYPE="n_plus_one_sql"
# One service per finding: leg (a), leg (b), leg (c).
SVC_FP="ackkind-orders"
SVC_INT="ackkind-payments"
SVC_BAD="ackkind-invoices"
CALLER="reviewer@lab"
WAIT_S=60
TRACE_BASE=$((0x6000))
TRACE_NUM=0

rm -rf "${TMP_DIR}"; mkdir -p "${TMP_DIR}"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
fail() { color_red   "    fail: $*"; }
die()  { color_red   "    error: $*"; exit 1; }

declare -a NAMES=() VERDICTS=() NOTES=()
record() { NAMES+=("$1"); VERDICTS+=("$2"); NOTES+=("$3"); }

declare -a PF_PIDS=()
cleanup() {
  for pid in ${PF_PIDS[@]+"${PF_PIDS[@]}"}; do
    kill "${pid}" 2>/dev/null || true
  done
  if [ "${KEEP_NAMESPACE:-no}" != "yes" ]; then
    kubectl delete namespace "${ISO_NS}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT

jqp() { python3 -c "import json,sys; d=json.load(sys.stdin); print($1)"; }
enc() { python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$1"; }

# $1 = method, $2 = path, $3 = body ("" for none), $4 = key ("" for none).
# Prints the HTTP code, leaves the body in ${TMP_DIR}/body.
daemon_api() {
  local args=(-s -o "${TMP_DIR}/body" -w '%{http_code}' -X "$1")
  [ -n "${3:-}" ] && args+=(-H "content-type: application/json" -d "$3")
  [ -n "${4:-}" ] && args+=(-H "X-API-Key: $4")
  curl "${args[@]}" "http://127.0.0.1:${ISO_DAEMON_PORT}$2"
}

# $1 = method, $2 = path, $3 = JSON body ("" for none). The caller is named by
# the proxy identity header the Hub is told to trust.
hub_api() {
  local args=(-s -o "${TMP_DIR}/body" -w '%{http_code}' -X "$1" -H "X-Forwarded-User: ${CALLER}")
  [ -n "${3:-}" ] && args+=(-H "content-type: application/json" -d "$3")
  curl "${args[@]}" "http://127.0.0.1:${ISO_HUB_PORT}$2"
}

# One N+1 trace of service $1 on table $2, in its own batch.
emit() {
  TRACE_NUM=$((TRACE_NUM + 1))
  python3 "${EMIT}" --endpoint "http://127.0.0.1:${ISO_DAEMON_PORT}" --service "$1" --shape n_plus_one \
    --table "$2" --trace-num "$((TRACE_BASE + TRACE_NUM))" \
    >> "${TMP_DIR}/send.log" 2>> "${TMP_DIR}/send.err" || die "emit_at.py failed for $1: $(tail -3 "${TMP_DIR}/send.err")"
}

# Prints the kind of the ack of signature $1 in the listing ${TMP_DIR}/body,
# "nokey" for a row without one, "norow" when the signature is not listed.
kind_in_body() {
  jqp "next((r.get('kind', 'nokey') for r in d if r.get('signature') == '$1'), 'norow')" < "${TMP_DIR}/body"
}

step "0. Pre-flight"
command -v kubectl >/dev/null || die "kubectl not on PATH"
command -v curl >/dev/null || die "curl not on PATH"
command -v python3 >/dev/null || die "python3 not on PATH"
python3 -c 'import opentelemetry.proto' 2>/dev/null \
  || die "emit_at.py needs opentelemetry-proto: pip install -r ${LAB_ROOT}/tools/tracegen/requirements.txt"

KEY_DIR="${HUB_ACK_KIND_KEY_DIR:-${LAB_ROOT}}"
READ_KEY_FILE="${KEY_DIR}/.perf-sentinel-read.key"
[ -f "${READ_KEY_FILE}" ] || die "no read key at ${READ_KEY_FILE}. Run: make up"
READ_KEY="$(cat "${READ_KEY_FILE}")"
# The ack key is the scenario's own, never stored: it lives as long as the namespace.
ACK_KEY="$(python3 -c 'import secrets; print(secrets.token_hex(24))')"

# The images under test are the ones the shared pair runs, seeded from the two
# branches with make seed-daemon-local and make seed-hub-local.
DAEMON_IMAGE="${HUB_ACK_KIND_DAEMON_IMAGE:-$(kubectl -n "${NS}" get deploy/perf-sentinel-daemon -o jsonpath='{.spec.template.spec.containers[0].image}')}"
HUB_IMAGE="${HUB_ACK_KIND_HUB_IMAGE:-$(kubectl -n "${NS}" get deploy/perf-sentinel-hub -o jsonpath='{.spec.template.spec.containers[0].image}')}"
[ -n "${DAEMON_IMAGE}" ] && [ -n "${HUB_IMAGE}" ] || die "no daemon or Hub image to run. Run: make seed-daemon-local and make seed-hub-local"

for _ in $(seq 1 60); do
  [ "$(kubectl get namespace "${ISO_NS}" -o jsonpath='{.status.phase}' 2>/dev/null)" = "Terminating" ] || break
  sleep 2
done
kubectl create namespace "${ISO_NS}" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
kubectl -n "${ISO_NS}" create secret generic api-keys \
  --from-literal=read-api-key="${READ_KEY}" --from-literal=ack-api-key="${ACK_KEY}" \
  --dry-run=client -o yaml | kubectl apply -f - >/dev/null

kubectl apply -f - >/dev/null <<EOF
---
apiVersion: v1
kind: ConfigMap
metadata: {name: daemon-config, namespace: ${ISO_NS}}
data:
  config.toml: |
    [daemon]
    listen_address = "0.0.0.0"
    listen_port_http = 14318
    listen_port_grpc = 14317
    api_enabled = true
    environment = "staging"
    # One trace per batch: a short TTL closes each trace before the next send.
    trace_ttl_ms = 1000

    # The key arrives as PERF_SENTINEL_ACK_API_KEY, the store on an emptyDir.
    [daemon.ack]
    enabled = true
    storage_path = "/var/lib/perf-sentinel/acks.jsonl"

    [daemon.correlation]
    enabled = false

    [detection]
    n_plus_one_min_occurrences = 5
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: daemon, namespace: ${ISO_NS}}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: daemon}}
  template:
    metadata: {labels: {app: daemon}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 65534
        runAsGroup: 65534
        fsGroup: 65534
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: perf-sentinel
          image: ${DAEMON_IMAGE}
          imagePullPolicy: Never
          args: [watch, --config, /etc/perf-sentinel/config.toml]
          ports: [{name: http, containerPort: 14318}]
          env:
            - name: PERF_SENTINEL_READ_API_KEY
              valueFrom: {secretKeyRef: {name: api-keys, key: read-api-key}}
            - name: PERF_SENTINEL_ACK_API_KEY
              valueFrom: {secretKeyRef: {name: api-keys, key: ack-api-key}}
          volumeMounts:
            - {name: config, mountPath: /etc/perf-sentinel, readOnly: true}
            - {name: acks, mountPath: /var/lib/perf-sentinel}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          readinessProbe:
            httpGet: {path: /health, port: http}
            periodSeconds: 2
      volumes:
        - name: config
          configMap: {name: daemon-config}
        - name: acks
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: daemon, namespace: ${ISO_NS}}
spec:
  selector: {app: daemon}
  ports: [{name: http, port: 14318, targetPort: http}]
---
apiVersion: v1
kind: ConfigMap
metadata: {name: hub-config, namespace: ${ISO_NS}}
data:
  appsettings.Production.json: |
    {"Hub": {
      "DatabasePath": "/data/hub.db",
      "PollInterval": "00:00:05",
      "HttpTimeout": "00:00:05",
      "Retention": "180.00:00:00",
      "ResolutionGrace": "01:00:00",
      "MaxReadLimit": 10000,
      "AckRelay": {"TrustIdentityHeader": true},
      "Sources": [{
        "Id": "${SOURCE_ID}", "Name": "ack kind lab daemon", "Environment": "${ENVIRONMENT}",
        "BaseUrl": "http://daemon.${ISO_NS}.svc.cluster.local:14318",
        "AuthHeaderName": "X-API-Key",
        "AckHeaderName": "X-API-Key"
      }]
    }}
---
apiVersion: apps/v1
kind: Deployment
metadata: {name: hub, namespace: ${ISO_NS}}
spec:
  replicas: 1
  strategy: {type: Recreate}
  selector: {matchLabels: {app: hub}}
  template:
    metadata: {labels: {app: hub}}
    spec:
      automountServiceAccountToken: false
      securityContext:
        runAsNonRoot: true
        runAsUser: 1654
        runAsGroup: 1654
        fsGroup: 1654
        seccompProfile: {type: RuntimeDefault}
      containers:
        - name: hub
          image: ${HUB_IMAGE}
          imagePullPolicy: Never
          ports: [{name: http, containerPort: 8080}]
          env:
            - name: ASPNETCORE_ENVIRONMENT
              value: Production
            - name: Hub__Sources__0__AuthHeaderValue
              valueFrom: {secretKeyRef: {name: api-keys, key: read-api-key}}
            - name: Hub__Sources__0__AckHeaderValue
              valueFrom: {secretKeyRef: {name: api-keys, key: ack-api-key}}
          volumeMounts:
            - {name: config, mountPath: /app/appsettings.Production.json, subPath: appsettings.Production.json, readOnly: true}
            - {name: data, mountPath: /data}
            - {name: tmp, mountPath: /tmp}
          securityContext:
            allowPrivilegeEscalation: false
            readOnlyRootFilesystem: true
            capabilities: {drop: [ALL]}
          readinessProbe:
            httpGet: {path: /health/ready, port: http}
            periodSeconds: 2
      volumes:
        - name: config
          configMap: {name: hub-config}
        - name: data
          emptyDir: {}
        - name: tmp
          emptyDir: {}
---
apiVersion: v1
kind: Service
metadata: {name: hub, namespace: ${ISO_NS}}
spec:
  selector: {app: hub}
  ports: [{name: http, port: 8080, targetPort: http}]
EOF
kubectl -n "${ISO_NS}" rollout status deploy/daemon --timeout=180s >/dev/null \
  || die "the isolated daemon did not become ready: $(kubectl -n "${ISO_NS}" logs deploy/daemon --tail=20 2>&1)"
kubectl -n "${ISO_NS}" rollout status deploy/hub --timeout=180s >/dev/null \
  || die "the isolated Hub did not become ready: $(kubectl -n "${ISO_NS}" logs deploy/hub --tail=20 2>&1)"

iso_forward() {  # $1 = service, $2 = local port, $3 = remote port, $4 = probe path
  local i pid
  kubectl -n "${ISO_NS}" port-forward "svc/$1" "$2:$3" >"${TMP_DIR}/pf-$1.log" 2>&1 &
  pid="$!"
  PF_PIDS+=("${pid}")
  disown "${pid}" 2>/dev/null || true
  for i in $(seq 1 40); do
    curl -sf "http://127.0.0.1:$2$4" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  return 1
}
iso_forward hub "${ISO_HUB_PORT}" 8080 /health/ready || die "the isolated Hub never answered on ${ISO_HUB_PORT}"
iso_forward daemon "${ISO_DAEMON_PORT}" 14318 /health || die "the isolated daemon never answered on ${ISO_DAEMON_PORT}"

# A Hub without the precision route, or a source it cannot relay to, would fail
# a later leg for the wrong reason.
CODE="$(hub_api GET /api/detectors/precision)"
[ "${CODE}" = "200" ] \
  || die "the Hub answered HTTP ${CODE} on GET /api/detectors/precision, 200 expected. Its image ${HUB_IMAGE} predates the route"
hub_api GET /api/sources >/dev/null
RELAY="$(jqp "next((s.get('ack_relay') for s in d if s['id'] == '${SOURCE_ID}'), None)" < "${TMP_DIR}/body")"
[ "${RELAY}" = "True" ] || die "the Hub reports ack_relay '${RELAY}' for ${SOURCE_ID}, true expected"
ok "isolated pair in ${ISO_NS}: daemon ${DAEMON_IMAGE}, Hub ${HUB_IMAGE}, poll every 5 s, relay on"

step "1. Three N+1 findings reach the daemon and the Hub"
emit "${SVC_FP}" orders
emit "${SVC_INT}" payments
emit "${SVC_BAD}" invoices
SIGS=""
for _ in $(seq 1 "${WAIT_S}"); do
  hub_api GET "/api/findings?source_id=${SOURCE_ID}&limit=100" >/dev/null
  SIGS="$(jqp "' '.join(next((f['finding']['signature'] for f in d if f['finding']['service'] == s and f['finding']['type'] == '${FINDING_TYPE}'), '') for s in ['${SVC_FP}', '${SVC_INT}', '${SVC_BAD}'])" < "${TMP_DIR}/body" 2>/dev/null || true)"
  [ "$(wc -w <<< "${SIGS}")" -eq 3 ] && break
  sleep 1
done
read -r SIG_FP SIG_INT SIG_BAD <<< "${SIGS}"
if [ -n "${SIG_BAD:-}" ]; then
  ok "the Hub holds the three: ${SIG_FP}, ${SIG_INT}, ${SIG_BAD}"
  record "three findings reach the Hub" PASS "${SVC_FP}, ${SVC_INT}, ${SVC_BAD}"
else
  fail "the Hub holds '${SIGS}' after ${WAIT_S} s"
  record "three findings reach the Hub" FAIL "$(head -c 200 "${TMP_DIR}/body")"
  die "no findings to acknowledge, the later legs would grade nothing"
fi

step "2. (a) A daemon ack with kind false_positive is mirrored with its kind"
CODE="$(daemon_api POST "/api/findings/$(enc "${SIG_FP}")/ack" \
  '{"by":"sre@lab","reason":"the batch is already one IN query","kind":"false_positive"}' "${ACK_KEY}")"
[ "${CODE}" = "201" ] || [ "${CODE}" = "200" ] || die "the daemon refused the ack (HTTP ${CODE}): $(head -c 200 "${TMP_DIR}/body")"
KIND=""
for _ in $(seq 1 "${WAIT_S}"); do
  hub_api GET "/api/sources/${SOURCE_ID}/acks" >/dev/null
  KIND="$(kind_in_body "${SIG_FP}")"
  [ "${KIND}" = "false_positive" ] && break
  sleep 1
done
if [ "${KIND}" = "false_positive" ]; then
  ok "GET /api/sources/${SOURCE_ID}/acks lists ${SIG_FP} as false_positive"
  record "a daemon ack is mirrored with its kind" PASS "kind ${KIND}"
else
  fail "the mirror lists ${SIG_FP} as '${KIND}'"
  record "a daemon ack is mirrored with its kind" FAIL "kind '${KIND}': $(head -c 200 "${TMP_DIR}/body")"
fi

step "3. (b) The Hub relays kind intentional to the daemon"
CODE="$(hub_api POST "/api/sources/${SOURCE_ID}/acks" \
  "{\"signature\":\"${SIG_INT}\",\"reason\":\"one query per payment provider, kept\",\"kind\":\"intentional\"}")"
RELAY_BODY="$(head -c 200 "${TMP_DIR}/body")"
daemon_api GET /api/acks "" "${ACK_KEY}" >/dev/null
DAEMON_KIND="$(kind_in_body "${SIG_INT}")"
DAEMON_BY="$(jqp "next((r.get('by') for r in d if r.get('signature') == '${SIG_INT}'), None)" < "${TMP_DIR}/body")"
hub_api GET "/api/sources/${SOURCE_ID}/acks" >/dev/null
MIRROR_KIND="$(kind_in_body "${SIG_INT}")"
if [ "${CODE}" = "204" ] && [ "${DAEMON_KIND}" = "intentional" ] && [ "${DAEMON_BY}" = "${CALLER}" ] \
   && [ "${MIRROR_KIND}" = "intentional" ]; then
  ok "204, the daemon lists ${SIG_INT} as intentional by ${CALLER}, the mirror follows at once"
  record "the Hub relays the kind to the daemon" PASS "204, daemon kind ${DAEMON_KIND} by ${DAEMON_BY}, mirror ${MIRROR_KIND}"
else
  fail "relay ${CODE} (${RELAY_BODY}), daemon kind '${DAEMON_KIND}' by '${DAEMON_BY}', mirror '${MIRROR_KIND}'"
  record "the Hub relays the kind to the daemon" FAIL "HTTP ${CODE}, daemon '${DAEMON_KIND}' by '${DAEMON_BY}', mirror '${MIRROR_KIND}'"
fi

step "4. (c) The Hub refuses kind wontfix and the daemon never sees it"
CODE="$(hub_api POST "/api/sources/${SOURCE_ID}/acks" \
  "{\"signature\":\"${SIG_BAD}\",\"reason\":\"no time\",\"kind\":\"wontfix\"}")"
REFUSAL="$(head -c 200 "${TMP_DIR}/body")"
daemon_api GET /api/acks "" "${ACK_KEY}" >/dev/null
DAEMON_KIND="$(kind_in_body "${SIG_BAD}")"
if [ "${CODE}" = "400" ] && [ "${DAEMON_KIND}" = "norow" ]; then
  ok "400 (${REFUSAL}), the daemon holds no ack of ${SIG_BAD}"
  record "an unknown kind is refused before the daemon" PASS "400, daemon: no row"
else
  fail "HTTP ${CODE} (${REFUSAL}), the daemon lists ${SIG_BAD} as '${DAEMON_KIND}'"
  record "an unknown kind is refused before the daemon" FAIL "HTTP ${CODE}, daemon '${DAEMON_KIND}'"
fi

step "5. (d) The detector precision counts the acks by kind and hides the shares"
# The mirror must have read both acks with an ok state before the count means anything.
WANT="3 2 0 1 1 0 False None None None None None None 1 0"
GOT=""
for _ in $(seq 1 "${WAIT_S}"); do
  hub_api GET "/api/detectors/precision?source_id=${SOURCE_ID}" >/dev/null
  GOT="$(jqp "' '.join(str(x) for x in next(([r['findings_total'], r['acked'], r['untyped'], r['false_positive'], r['intentional'], r['other'], r['shown'], r['fp_rate'], r['fp_ci_low'], r['fp_ci_high'], r['effective_rate'], r['effective_ci_low'], r['effective_ci_high']] for r in d['detectors'] if r['finding_type'] == '${FINDING_TYPE}'), ['missing']) + [d['sources_counted'], d['sources_skipped']])" < "${TMP_DIR}/body")"
  [ "${GOT}" = "${WANT}" ] && break
  sleep 1
done
if [ "${GOT}" = "${WANT}" ]; then
  ok "${FINDING_TYPE}: 3 findings, 2 acked (1 false_positive, 1 intentional), shown false, shares null"
  record "precision counts by kind, shares hidden under 5" PASS "total acked untyped fp int other shown shares... counted skipped: ${GOT}"
else
  fail "precision reads '${GOT}', '${WANT}' expected: $(head -c 400 "${TMP_DIR}/body")"
  record "precision counts by kind, shares hidden under 5" FAIL "got '${GOT}'"
fi

# === Report ===
{
  echo "# Scenario: ${SCENARIO}"
  echo
  echo "Daemon: \`${DAEMON_IMAGE}\`"
  echo
  echo "Hub: \`${HUB_IMAGE}\`"
  echo
  echo "Isolated pair in namespace \`${ISO_NS}\`, source \`${SOURCE_ID}\`, Hub poll every 5 s, ack relay on with the proxy identity header trusted."
  echo
  echo "| Sub-test | Verdict | Note |"
  echo "| --- | --- | --- |"
  for i in "${!NAMES[@]}"; do
    echo "| ${NAMES[$i]} | ${VERDICTS[$i]} | ${NOTES[$i]} |"
  done
} > "${REPORT}"

step "Report written to ${REPORT}"
for v in "${VERDICTS[@]}"; do
  [ "${v}" = "PASS" ] || { color_red "SCENARIO FAILED"; exit 1; }
done
color_green "SCENARIO PASSED"
