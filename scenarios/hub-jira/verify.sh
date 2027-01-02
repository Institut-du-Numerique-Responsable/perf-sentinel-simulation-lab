#!/usr/bin/env bash
# hub-jira: the optional Jira link of the recap actions, end to end, from a
# real daemon's findings to the tickets, the reads and the verdict comments of
# a Hub talking to a fake Jira, once per flavor (Cloud, then Data Center).
#
# A local PerfSentinelHub process (a Release build, no cluster, no Docker)
# knows one source, hjr-lab, the local daemon that pushes to it and that it
# polls (a reachable source, whose sealed days count). The daemon receives
# five N+1 of one service, then a redundant SELECT on /api/orders, the twin of
# the first. Jira is scenarios/hub-jira/fake_jira.py on loopback, of the
# flavor under test, with a journal of every call. Hub:Jira:PollInterval is
# one minute, the minimum, and GraceDays 1.
#
#   J1 "Take" (POST /api/actions/jira, mode take) creates one ticket in the
#      default project, with the flavor's text format, auth scheme and labels;
#      a second take is a 409 action_linked and creates nothing.
#   J2 an assigned ticket (assignee from /api/jira/assignable, the flavor's
#      person field) put in progress in Jira: the sync reads `indeterminate`,
#      the action goes in_progress by jira:<key>, the assignee shows.
#   J3 a ticket done three days ago, a clean sealed day inside the grace and a
#      detection after it: one comment "after it was marked done" (contradicted,
#      which without the grace would read came_back), and no second one at the
#      next pass.
#   J4 the twin that appeared after the link joins the action by itself, a
#      member attached by jira-sync, no ticket of its own, read only in the
#      recap; a twin already there when its N+1 was linked stays apart, and a
#      take on it answers 409 jira_twin_linked with that ticket.
#   J5 a ticket moved to another project: the batch search answers it under
#      its new key, the old key is read alone, the link follows the new key and
#      stays linked.
#   J6 a deleted ticket: the batch search is a 400, the key read alone a 404,
#      the link turns broken and the action keeps its status.
#   J7 an expired token (every call a 401): nothing changes status, a take is a
#      502 jira_unauthorized that writes nothing, /api/status carries
#      jira_unauthorized and the last success, one warning 2701 over two passes;
#      a valid token again clears it (2702) and the status follows Jira again.
#      The token is in no log, no answer and no journal line.
#   J8 "Resume" of the contradicted action creates a ticket related (Relates)
#      to the old one, the action back to do, following the new key.
#
# What is forged: the ledger page a previous daemon instance would have
# pushed for the two days before yesterday and yesterday (the planted N+1
# detected yesterday only), and the done date Jira gives the J3 ticket. Every
# finding, ticket, read and comment is the daemon's, the Hub's and the fake's.
set -euo pipefail

SCENARIO="hub-jira"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
SELF="${BASH_SOURCE[0]}"

# The parent run: one child per flavor, then one report.
if [ -z "${HJR_FLAVOR:-}" ]; then
  rm -f "${REPORT}" /tmp/scenario-${SCENARIO}-*-report.md
  FLAVORS="${HJR_FLAVORS:-cloud datacenter}"
  for flavor in ${FLAVORS}; do
    HJR_FLAVOR="${flavor}" bash "${SELF}" || exit $?
  done
  for flavor in ${FLAVORS}; do
    [ -f "/tmp/scenario-${SCENARIO}-${flavor}-report.md" ] || exit 0  # a child skipped
  done
  {
    echo "# Scenario: ${SCENARIO}"
    for flavor in ${FLAVORS}; do echo ""; cat "/tmp/scenario-${SCENARIO}-${flavor}-report.md"; done
    echo ""
    echo "Verdict: **PASS**"
  } > "${REPORT}"
  printf "\033[32m%s\033[0m\n" "PASS, flavors ${FLAVORS}, report at ${REPORT}"
  exit 0
fi

FLAVOR="${HJR_FLAVOR}"
case "${FLAVOR}" in
  cloud) HUB_FLAVOR=Cloud; API=3; SEARCH_PATH="/rest/api/3/search/jql"; SCHEME=Basic ;;
  datacenter) HUB_FLAVOR=DataCenter; API=2; SEARCH_PATH="/rest/api/2/search"; SCHEME=Bearer ;;
  *) echo "HJR_FLAVOR must be cloud or datacenter, not ${FLAVOR}" >&2; exit 2 ;;
esac
FREPORT="/tmp/scenario-${SCENARIO}-${FLAVOR}-report.md"
rm -f "${FREPORT}"
TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/${SCENARIO}-${FLAVOR}.XXXXXX")"
HERE="$(cd "$(dirname "${SELF}")" && pwd)"

PERF_SENTINEL_REPO_PATH="${PERF_SENTINEL_REPO_PATH:-${HOME}/RustroverProjects/perf-sentinel}"
PERF_SENTINEL_LOCAL_BIN="${PERF_SENTINEL_LOCAL_BIN:-${PERF_SENTINEL_REPO_PATH}/target/release/perf-sentinel}"
PERF_SENTINEL_HUB_REPO_PATH="${PERF_SENTINEL_HUB_REPO_PATH:-${HOME}/RiderProjects/PerfSentinelHub}"
HUB_DLL="${PERF_SENTINEL_HUB_DLL:-${PERF_SENTINEL_HUB_REPO_PATH}/PerfSentinelHub/bin/Release/net10.0/PerfSentinelHub.dll}"
BASE_PORT="${HJR_BASE_PORT:-14990}"
HUB_PORT="${BASE_PORT}"
D_HTTP=$((BASE_PORT + 1)); D_GRPC=$((BASE_PORT + 2))
JIRA_PORT=$((BASE_PORT + 3))
HUB_URL="http://127.0.0.1:${HUB_PORT}"
JIRA_URL="http://127.0.0.1:${JIRA_PORT}"
SOURCE="hjr-lab"
SVC="hjr-shop"
K="${HJR_K:-6}"
OWNER="alice.martin@acme.com"
JIRA_USER="robot@lab.example"
IMPORT_KEY="$(python3 -c 'print("j" * 40)')"
JIRA_TOKEN="$(python3 -c 'import secrets; print("tok-" + secrets.token_urlsafe(24))')"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_yellow() { printf "\033[33m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> [${FLAVOR}] $*"; }
CHECKS=0
ok()   { CHECKS=$((CHECKS + 1)); color_green "    ok: $*"; }
die()  { color_red   "    error: [${FLAVOR}] $*"; exit 1; }
skip() { color_yellow "    skip: $*, scenario skipped"; trap - EXIT; rm -rf "${TMP_DIR}"; exit 0; }

PIDS=()
HUB_PID=""
cleanup() {
  [ -z "${HUB_PID}" ] || kill "${HUB_PID}" 2>/dev/null || true
  for pid in "${PIDS[@]}"; do kill "${pid}" 2>/dev/null || true; done
  if [ "${KEEP_TMP:-no}" = "yes" ]; then echo "kept ${TMP_DIR}"; else rm -rf "${TMP_DIR}"; fi
  return 0
}
trap cleanup EXIT

wait_http() {  # $1 = url, $2 = what
  for _ in $(seq 1 60); do
    curl -fsS "$1" >/dev/null 2>&1 && return 0
    sleep 0.5
  done
  die "$2 not ready on $1"
}

# req NAME METHOD PATH [curl args...]: body in NAME.body, prints the code.
req() {
  local name="$1" method="$2" path="$3"; shift 3
  curl -sS -o "${TMP_DIR}/${name}.body" -w '%{http_code}' --max-time 20 -X "${method}" "$@" "${HUB_URL}${path}"
}
expect_code() {  # $1 = what, $2 = got, $3 = want, $4 = name
  [ "$2" = "$3" ] || die "$1: HTTP $2, want $3 ($(head -c 400 "${TMP_DIR}/$4.body" 2>/dev/null))"
}
jira_write() {  # $1 = name, $2 = JSON body; as alice
  req "$1" POST /api/actions/jira -H 'Content-Type: application/json' -H "X-Forwarded-User: ${OWNER}" --data "$2"
}
admin() {  # $1 = op, $2 = JSON body; prints the fake's answer
  curl -fsS -X POST -H 'Content-Type: application/json' --data "$2" "${JIRA_URL}/__admin/$1" || die "the fake refused admin $1 $2"
}
now_ms() { python3 -c 'import time; print(int(time.time() * 1000))'; }

# py NAME EXPR...: python over $TMP_DIR with j(name), q(sql, *args) on the Hub's database (read only),
# fake() the fake's state, journal() its entries, text(body) a ticket text as plain text.
py() {
  python3 - "${TMP_DIR}" "${JIRA_URL}" "$@" <<'PY'
import json, re, sqlite3, sys, urllib.request
d, jira = sys.argv[1], sys.argv[2]
sys.argv = sys.argv[2:]
body = lambda n: open(f"{d}/{n}.body", encoding="utf-8").read()
j = lambda n: json.loads(body(n))
def q(sql, *a):
    c = sqlite3.connect(f"file:{d}/hub.db?mode=ro", uri=True, timeout=10)
    try:
        return c.execute(sql, a).fetchall()
    finally:
        c.close()
fake = lambda: json.load(urllib.request.urlopen(jira + "/__admin/state", timeout=10))
def journal():
    try:
        return [json.loads(l) for l in open(f"{d}/journal.ndjson", encoding="utf-8")]
    except FileNotFoundError:
        return []
def text(b):
    # ADF: every text node; wiki markup: without its {{ }} and escapes.
    if isinstance(b, dict) or isinstance(b, list):
        out = []
        def walk(n):
            if isinstance(n, dict):
                if isinstance(n.get("text"), str):
                    out.append(n["text"])
                for v in n.values():
                    walk(v)
            elif isinstance(n, list):
                for v in n:
                    walk(v)
        walk(b)
        return " ".join(out)
    return re.sub(r"\\(.)", r"\1", b.replace("{{", "").replace("}}", "")).replace("​", "")
exec(sys.argv[1])
PY
}

step "Prerequisites"
[ -x "${PERF_SENTINEL_LOCAL_BIN}" ] \
  || skip "no daemon binary at ${PERF_SENTINEL_LOCAL_BIN} (cargo build --release in ${PERF_SENTINEL_REPO_PATH})"
[ -f "${HUB_DLL}" ] \
  || skip "no Hub build at ${HUB_DLL} (dotnet build PerfSentinelHub.sln -c Release, or set PERF_SENTINEL_HUB_DLL)"
command -v dotnet >/dev/null || skip "dotnet not on PATH, the Hub runs as a local process"
python3 -c 'import opentelemetry.proto' 2>/dev/null \
  || skip "the OTLP payload needs opentelemetry-proto (pip install opentelemetry-proto)"
for port in "${HUB_PORT}" "${D_HTTP}" "${D_GRPC}" "${JIRA_PORT}"; do
  python3 -c "import socket,sys; socket.create_connection(('127.0.0.1', int(sys.argv[1])), 1)" "${port}" 2>/dev/null \
    && die "port ${port} already answers, stop that process or set HJR_BASE_PORT"
done
BIN_VERSION="$("${PERF_SENTINEL_LOCAL_BIN}" --version | awk '{print $2}')"
ok "daemon: ${PERF_SENTINEL_LOCAL_BIN} ${BIN_VERSION}"
ok "Hub: ${HUB_DLL}"
# The days are UTC days, and a flavor takes about seven minutes: a run across midnight would split them.
TO_MIDNIGHT="$(python3 -c 'import time; print(86400 - int(time.time()) % 86400)')"
if [ "${TO_MIDNIGHT}" -lt 900 ]; then
  color_yellow "    ${TO_MIDNIGHT} s to UTC midnight: waiting it out so the run stays within one day"
  sleep $((TO_MIDNIGHT + 5))
fi
read -r TODAY <<< "$(python3 -c 'import time; print(int(time.time()) // 86400)')"
DONE_DAY=$((TODAY - 3))    # the day Jira says the J3 ticket went done
CLEAN_DAY=$((TODAY - 2))   # sealed, no detection: inside the one-day grace
HIT_DAY=$((TODAY - 1))     # sealed, the planted N+1 detected

# --- the fake Jira -------------------------------------------------------------
printf '%s' "${JIRA_TOKEN}" > "${TMP_DIR}/jira.token"
chmod 600 "${TMP_DIR}/jira.token"
python3 "${HERE}/fake_jira.py" --flavor "${FLAVOR}" --port "${JIRA_PORT}" --journal "${TMP_DIR}/journal.ndjson" \
  --user "${JIRA_USER}" --token-file "${TMP_DIR}/jira.token" >> "${TMP_DIR}/jira.log" 2>&1 &
PIDS+=($!); disown "$!" 2>/dev/null || true
wait_http "${JIRA_URL}/__admin/state" "the fake Jira"
# The fake's own check: a wrong token is a 401, the right one a 200, on this flavor's search only.
if [ "${FLAVOR}" = cloud ]; then
  GOOD=(-u "${JIRA_USER}:${JIRA_TOKEN}"); BAD=(-u "${JIRA_USER}:not-the-token")
else
  GOOD=(-H "Authorization: Bearer ${JIRA_TOKEN}"); BAD=(-H "Authorization: Bearer not-the-token")
fi
fake_search() { curl -sS -o /dev/null -w '%{http_code}' -X POST -H 'Content-Type: application/json' "$@"; }
[ "$(fake_search "${BAD[@]}" --data '{"jql":"key in (OPS-1)"}' "${JIRA_URL}${SEARCH_PATH}")" = 401 ] \
  || die "the fake Jira does not refuse a wrong token"
[ "$(fake_search "${GOOD[@]}" --data '{"jql":"key in (OPS-1)"}' "${JIRA_URL}${SEARCH_PATH}")" = 400 ] \
  || die "the fake Jira does not answer 400 for an unknown key in a search"
OTHER_SEARCH="/rest/api/$((5 - API))/search"
[ "$(fake_search "${GOOD[@]}" --data '{"jql":"key in (OPS-1)"}' "${JIRA_URL}${OTHER_SEARCH}")" = 404 ] \
  || die "the fake Jira serves the other flavor's API"
sleep 0.5  # the fake journals a call just after answering it
: > "${TMP_DIR}/journal.ndjson"
ok "fake Jira ${FLAVOR} on ${JIRA_URL}: a wrong token 401, an unknown key 400, the other flavor's API 404"

# --- daemon ------------------------------------------------------------------
printf '%s' "${IMPORT_KEY}" > "${TMP_DIR}/hub.key"
chmod 600 "${TMP_DIR}/hub.key"
cat > "${TMP_DIR}/daemon.toml" <<EOF
[daemon]
listen_address = "127.0.0.1"
listen_port_http = ${D_HTTP}
listen_port_grpc = ${D_GRPC}
api_enabled = true
trace_ttl_ms = 1000
findings_stdout = false

# Never the operator's own ack store.
[daemon.ack]
enabled = false

[daemon.hub_export]
enabled = true
endpoint = "${HUB_URL}/api/import/findings"
source_id = "${SOURCE}"
api_key_file = "${TMP_DIR}/hub.key"
flush_interval_secs = 1

[detection]
n_plus_one_min_occurrences = 5
EOF
"${PERF_SENTINEL_LOCAL_BIN}" watch --config "${TMP_DIR}/daemon.toml" >> "${TMP_DIR}/daemon.log" 2>&1 &
PIDS+=($!); disown "$!" 2>/dev/null || true
wait_http "http://127.0.0.1:${D_HTTP}/api/status" "the daemon"

# --- the Hub -----------------------------------------------------------------
JIRA_ENV=(
  Hub__Jira__Flavor="${HUB_FLAVOR}"
  Hub__Jira__BaseUrl="${JIRA_URL}"
  Hub__Jira__Token="${JIRA_TOKEN}"
  Hub__Jira__DefaultProject=OPS
  Hub__Jira__PollInterval=00:01:00
  Hub__Jira__GraceDays=1
  Hub__Jira__Language=en
)
if [ "${FLAVOR}" = cloud ]; then JIRA_ENV+=(Hub__Jira__User="${JIRA_USER}"); fi
(
  cd "$(dirname "${HUB_DLL}")"
  export ASPNETCORE_URLS="${HUB_URL}"
  export Hub__DatabasePath="${TMP_DIR}/hub.db"
  export Hub__Analysis__ReportDirectory="${TMP_DIR}/reports"
  export Hub__PollInterval="00:00:02"
  export Hub__HttpTimeout="00:00:02"
  export Hub__UpdateCheck__Enabled="false"
  export Hub__AckRelay__TrustIdentityHeader=true
  export Hub__Sources__0__Id="${SOURCE}" Hub__Sources__0__Name="lab daemon" Hub__Sources__0__Environment="lab"
  # The daemon itself: a reachable source, the only kind whose sealed days count.
  export Hub__Sources__0__BaseUrl="http://127.0.0.1:${D_HTTP}"
  export Hub__Sources__0__ImportApiKey="${IMPORT_KEY}"
  for kv in "${JIRA_ENV[@]}"; do export "${kv?}"; done
  exec dotnet "$(basename "${HUB_DLL}")"
) >> "${TMP_DIR}/hub.log" 2>&1 &
HUB_PID=$!
disown "${HUB_PID}" 2>/dev/null || true
mkdir -p "${TMP_DIR}/reports"
wait_http "${HUB_URL}/health/ready" "the Hub"
HUB_VERSION="$(curl -fsS "${HUB_URL}/api/status" | python3 -c 'import json,sys; print(json.load(sys.stdin).get("version", "?"))')"
ok "Hub ${HUB_VERSION} on ${HUB_URL}, Hub:Jira ${HUB_FLAVOR} at ${JIRA_URL}"
for _ in $(seq 1 40); do
  [ "$(py 'print(q("SELECT unreachable_since_ms IS NULL FROM source_state WHERE source_id = ?", sys.argv[2]))' "${SOURCE}" 2>/dev/null)" = "[(1,)]" ] && break
  sleep 0.5
done
[ "$(py 'print(q("SELECT unreachable_since_ms IS NULL FROM source_state WHERE source_id = ?", sys.argv[2]))' "${SOURCE}" 2>/dev/null)" = "[(1,)]" ] \
  || die "the Hub never polled ${SOURCE} at the daemon"

# --- load ----------------------------------------------------------------------
cat > "${TMP_DIR}/build_payload.py" <<'PY'
import sys, time
from opentelemetry.proto.collector.trace.v1 import trace_service_pb2 as svc
from opentelemetry.proto.common.v1 import common_pb2 as common
from opentelemetry.proto.resource.v1 import resource_pb2 as resource
from opentelemetry.proto.trace.v1 import trace_pb2 as trace

out, service, count, mode = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
now = time.time_ns()
ROUTES = [("/api/orders", "orders"), ("/api/invoices", "invoices"), ("/api/carts", "carts"),
          ("/api/users", "users"), ("/api/items", "items")]

def kv(k, v):
    return common.KeyValue(key=k, value=common.AnyValue(string_value=v))

def one(tid, route, table, same_id):
    # One HTTP root and six SELECTs: by id 1..6 an N+1, all by id 7 a redundant query.
    trace_id = tid.to_bytes(16, "big")
    root = (1).to_bytes(8, "big")
    spans = [trace.Span(trace_id=trace_id, span_id=root, name="GET " + route, kind=trace.Span.SPAN_KIND_SERVER,
                        start_time_unix_nano=now, end_time_unix_nano=now + 50_000_000,
                        attributes=[kv("http.route", route)])]
    for i in range(6):
        start = now + (i + 1) * 1_000_000
        spans.append(trace.Span(
            trace_id=trace_id, span_id=(i + 2).to_bytes(8, "big"), parent_span_id=root,
            name="SELECT", kind=trace.Span.SPAN_KIND_CLIENT,
            start_time_unix_nano=start, end_time_unix_nano=start + 500_000,
            attributes=[kv("db.system", "postgresql"),
                        kv("db.statement", "SELECT * FROM %s WHERE id = %d" % (table, 7 if same_id else i + 1))]))
    return spans

# A twin: the redundant SELECT of a route's N+1, same service, endpoint and template hash.
TWINS = {"twin": ("/api/orders", "orders", 9000), "twin_early": ("/api/invoices", "invoices", 9500)}
if mode == "n1":
    spans = [s for r, (route, table) in enumerate(ROUTES) for t in range(count)
             for s in one(1000 * (r + 1) + t, route, table, False)]
else:
    route, table, first = TWINS[mode]
    spans = [s for t in range(count) for s in one(first + t, route, table, True)]
rs = trace.ResourceSpans(resource=resource.Resource(attributes=[kv("service.name", service)]),
                         scope_spans=[trace.ScopeSpans(spans=spans)])
open(out, "wb").write(svc.ExportTraceServiceRequest(resource_spans=[rs]).SerializeToString())
PY
post_load() {  # $1 = mode
  python3 "${TMP_DIR}/build_payload.py" "${TMP_DIR}/$1.pb" "${SVC}" "${K}" "$1"
  CODE="$(curl -sS -o /dev/null -w '%{http_code}' --max-time 10 -X POST "http://127.0.0.1:${D_HTTP}/v1/traces" \
    -H 'Content-Type: application/x-protobuf' --data-binary @"${TMP_DIR}/$1.pb")"
  [ "${CODE}" = "200" ] || die "OTLP POST ($1) answered ${CODE}"
}
step "Post ${K} N+1 traces on each of five routes"
post_load n1
SIGS=""
for _ in $(seq 1 40); do
  SIGS="$(curl -fsS "http://127.0.0.1:${D_HTTP}/api/detections?limit=5000" | python3 -c '
import json, sys
p, svc = json.load(sys.stdin), sys.argv[1]
rows = [r["signature"] for r in p["counts"] if r["signature"].startswith("n_plus_one_sql:" + svc + ":")]
out = [next((s for s in rows if ":_api_%s:" % r in s), None) for r in ("orders", "invoices", "carts", "users", "items")]
if None not in out:
    print(" ".join(out))
' "${SVC}" 2>/dev/null || true)"
  [ -n "${SIGS}" ] && break
  sleep 0.5
done
[ -n "${SIGS}" ] || die "the daemon never detected the five N+1"
read -r SIG_ORDERS SIG_INVOICES SIG_CARTS SIG_USERS SIG_ITEMS <<< "${SIGS}"
ok "the daemon detects five N+1 of ${SVC}"

# twin_sig ROUTE: the redundant_sql the daemon detects on that route, empty while it has none.
twin_sig() {
  curl -fsS "http://127.0.0.1:${D_HTTP}/api/detections?limit=5000" | python3 -c '
import json, sys
p, svc, route = json.load(sys.stdin), sys.argv[1], sys.argv[2]
print(next((r["signature"] for r in p["counts"] if r["signature"].startswith("redundant_sql:" + svc + ":") and (":_api_%s:" % route) in r["signature"]), ""))
' "${SVC}" "$1" 2>/dev/null || true
}
# hub_holds SIG...: the Hub stores every one of these findings, within 60 s.
hub_holds() {
  for _ in $(seq 1 60); do
    [ "$(py 'print(q("SELECT count(*) FROM findings WHERE signature IN (SELECT value FROM json_each(?))", json.dumps(sys.argv[2:])))' \
      "$@" 2>/dev/null)" = "[($#,)]" ] && return 0
    sleep 1
  done
  return 1
}

# Before any ticket: a twin of the /api/invoices N+1, which J4 shows the sync leaves apart.
step "Post ${K} redundant SELECTs on /api/invoices, a twin already there when its N+1 is linked"
post_load twin_early
SIG_TWIN_EARLY=""
for _ in $(seq 1 40); do
  SIG_TWIN_EARLY="$(twin_sig invoices)"
  [ -n "${SIG_TWIN_EARLY}" ] && break
  sleep 0.5
done
[ -n "${SIG_TWIN_EARLY}" ] || die "the daemon never detected the redundant SELECT on /api/invoices"
[ "${SIG_TWIN_EARLY#*:}" = "${SIG_INVOICES#*:}" ] || die "the redundant SELECT is no twin: ${SIG_TWIN_EARLY} against ${SIG_INVOICES}"
ok "twin ${SIG_TWIN_EARLY%%:*} of the /api/invoices ${SIG_INVOICES%%:*}, before any ticket"

hub_holds "${SIG_ORDERS}" "${SIG_INVOICES}" "${SIG_CARTS}" "${SIG_USERS}" "${SIG_ITEMS}" "${SIG_TWIN_EARLY}" \
  || die "the Hub does not hold the six findings after 60 s"
ok "the Hub holds the six findings"

# --- J1 ------------------------------------------------------------------------
# Hub 0.26.0 reads a ticket's carbon over the seven UTC days up to today, no longer eight, and writes it
# as the recap does: the range and its basis, "at least" while a source sends no coefficient. A previous
# instance's page prices the /api/orders N+1 on day TODAY-6, inside the window, and on day TODAY-7, just
# outside it; today's daemon (no [green]) sends no coefficient.
CARBON_TEXT=""
if python3 -c 'import sys; v = lambda s: tuple(int(x) for x in s.split("-")[0].split("."))
sys.exit(0 if v(sys.argv[1]) >= (0, 26, 0) else 1)' "${HUB_VERSION}" 2>/dev/null; then
  step "Push the priced days a previous instance would have pushed for days $((TODAY - 7)) and $((TODAY - 6))"
  python3 - "${SIG_ORDERS}" "${TODAY}" > "${TMP_DIR}/priced.json" <<'PY'
import json, sys, uuid
sig, today = sys.argv[1], int(sys.argv[2])
# Day -7 (outside): 6, 4 and 9 g. Day -6 (inside): 3, 2 and 5 g. Ten extra I/O each.
def day(d, g, low, high):
    return {"day": d, "sealed": True, "gap": False, "overflow_detections": 0, "overflow_extra_io_ops": 0,
            "shed_traces": 0, "ingest_rejected": 0, "sampling_rate": 1.0, "avoidable_gco2": g,
            "avoidable_gco2_low": low, "avoidable_gco2_high": high, "energy_models": ["io_proxy_v3"],
            "avoidable_io_ops": 10, "total_io_ops": 20}
print(json.dumps({
    "ledger_id": str(uuid.uuid4()), "started_ms": (today - 7) * 86_400_000 + 3_600_000,
    "current_day": today - 6, "oldest_day": today - 7, "sealed_through": today - 6, "next_after": None,
    "counts": [{"day": today - d, "signature": sig, "detections": 2, "extra_io_ops": 10} for d in (7, 6)],
    "days": [day(today - 7, 6.0, 4.0, 9.0), day(today - 6, 3.0, 2.0, 5.0)],
}))
PY
  CODE="$(req priced POST "/api/import/detections?source_id=${SOURCE}" -H "X-API-Key: ${IMPORT_KEY}" \
    -H 'Content-Type: application/json' --data-binary @"${TMP_DIR}/priced.json")"
  case "${CODE}" in 2*) ;; *) die "the priced page import answered ${CODE}: $(head -c 400 "${TMP_DIR}/priced.body")" ;; esac
  # Day -6 alone, the range of its priced day; with day -7 it would read 6 g to 14 g.
  CARBON_TEXT="at least 2 g to 5 g CO₂e, estimate, from the I/O proxy, uncertainty ×/÷10, 1 source without a coefficient on 1 day"
  ok "days $((TODAY - 7)) and $((TODAY - 6)) priced for ${SIG_ORDERS%%:*} (HTTP ${CODE})"
fi

step "J1 Take creates one ticket"
CODE="$(jira_write j1 "{\"signature\":\"${SIG_ORDERS}\",\"mode\":\"take\"}")"
case "${CODE}" in 404|405) die "J1 POST /api/actions/jira is a ${CODE}: Hub ${HUB_VERSION} has no Jira link" ;; esac
expect_code "J1 take /api/orders" "${CODE}" 201 j1
KEY_ORDERS="$(py 'a = j("j1"); l = a["jira"]
assert a["status"] == "in_progress" and a["owner"] == sys.argv[2], a
assert l["state"] == "linked" and l["category"] is None and re.fullmatch(r"OPS-\d+", l["issue_key"]), l
assert l["url"] == sys.argv[3] + "/browse/" + l["issue_key"], l["url"]
print(l["issue_key"])' "${OWNER}" "${JIRA_URL}")" || die "J1 the answer: $(cat "${TMP_DIR}/j1.body")"
J1="$(py 'f = fake(); i = f["issues"][sys.argv[2]]["fields"]; cloud = sys.argv[4] == "cloud"
creates = [e for e in journal() if e["method"] == "POST" and e["path"].endswith("/issue")]
desc = i["description"]
checks = {
    "one create": len(creates) == 1 and creates[0]["status"] == 201,
    "project OPS": i["project"] == {"key": "OPS"},
    "type Task": i["issuetype"] == {"name": "Task"},
    "label perf-sentinel": i["labels"] == ["perf-sentinel"],
    "summary names the endpoint": "/api/orders" in i["summary"],
    "the flavor text format": (isinstance(desc, dict) and desc.get("type") == "doc") if cloud else isinstance(desc, str),
    "the signature in the text": sys.argv[3] in text(desc),
    "taken by alice": "Taken from Perf Sentinel Hub by " + sys.argv[5] in text(desc),
    "the carbon of seven days": sys.argv[6] in text(desc) if sys.argv[6] else "CO₂e" not in text(desc),
    "no assignee": "assignee" not in i,
}
bad = [k for k, v in checks.items() if not v]
print("; ".join(bad) or "ok")' "${KEY_ORDERS}" "${SIG_ORDERS}" "${FLAVOR}" "${OWNER}" "${CARBON_TEXT}")"
[ "${J1}" = "ok" ] || die "J1 the ticket in Jira: ${J1} ($(py 'print(text(fake()["issues"][sys.argv[2]]["fields"]["description"]))' "${KEY_ORDERS}" | grep -iE "co(2|₂)e"))"
CODE="$(jira_write j1-again "{\"signature\":\"${SIG_ORDERS}\",\"mode\":\"take\"}")"
expect_code "J1 a second take" "${CODE}" 409 j1-again
py 'assert j("j1-again")["code"] == "action_linked", j("j1-again")' || die "J1 the second take: $(cat "${TMP_DIR}/j1-again.body")"
[ "$(py 'print(len(fake()["issues"]))')" = 1 ] || die "J1 the second take created a ticket"
ok "201 ${KEY_ORDERS} in_progress by ${OWNER}; Jira holds one Task in OPS, label perf-sentinel, the signature in its $([ "${FLAVOR}" = cloud ] && echo ADF || echo 'wiki markup') text; a second take 409 action_linked, no create"

# The fake's own check on a real ticket: only the fields asked, a status name unlike its key, a non-UTC offset.
curl -fsS "${GOOD[@]}" "${JIRA_URL}/rest/api/${API}/issue/${KEY_ORDERS}?fields=status,statuscategorychangedate" -o "${TMP_DIR}/fake-read.body" \
  || die "the fake's single read of ${KEY_ORDERS}"
curl -fsS "${GOOD[@]}" -X POST -H 'Content-Type: application/json' --data "{\"jql\":\"key in (${KEY_ORDERS})\"}" \
  "${JIRA_URL}${SEARCH_PATH}" -o "${TMP_DIR}/fake-search.body" || die "the fake's search of ${KEY_ORDERS}"
py 'f = j("fake-read")["fields"]
assert sorted(f) == ["status", "statuscategorychangedate"], sorted(f)
assert f["status"] == {"name": "To Do", "statusCategory": {"key": "new"}}, f["status"]
assert re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}\+0100", f["statuscategorychangedate"]), f["statuscategorychangedate"]
i = j("fake-search")["issues"][0]
assert ("fields" not in i) if sys.argv[2] == "cloud" else ("assignee" in i["fields"]), i' "${FLAVOR}" \
  || die "the fake does not answer fields, status names or dates as Jira does"
ok "fake: a read with ?fields= answers those fields only, status 'To Do' for key new, dates at +0100; a search without fields answers $([ "${FLAVOR}" = cloud ] && echo 'id and key only' || echo 'every navigable field')"

step "Open the other tickets: an assigned one, two taken"
CODE="$(req assignable GET "/api/jira/assignable?project=OPS&query=ada" -H "X-Forwarded-User: ${OWNER}")"
expect_code "GET /api/jira/assignable" "${CODE}" 200 assignable
ADA="$(py 'p = j("assignable"); assert [x["display"] for x in p] == ["Ada Lovelace"], p; print(p[0]["id"])')" \
  || die "the assignable people: $(cat "${TMP_DIR}/assignable.body")"
CODE="$(jira_write assign "{\"signature\":\"${SIG_INVOICES}\",\"mode\":\"assign\",\"assignee_id\":\"${ADA}\"}")"
expect_code "assign /api/invoices to Ada" "${CODE}" 201 assign
KEY_INVOICES="$(py 'a = j("assign"); assert a["status"] == "todo" and a["owner"] is None, a; print(a["jira"]["issue_key"])')" \
  || die "the assign answer: $(cat "${TMP_DIR}/assign.body")"
FIELD="$([ "${FLAVOR}" = cloud ] && echo accountId || echo name)"
py 'i = fake()["issues"][sys.argv[2]]["fields"]; assert i.get("assignee") == {sys.argv[3]: sys.argv[4]}, i.get("assignee")' \
  "${KEY_INVOICES}" "${FIELD}" "${ADA}" || die "the assigned ticket's assignee field"
CODE="$(jira_write take-carts "{\"signature\":\"${SIG_CARTS}\",\"mode\":\"take\"}")"
expect_code "take /api/carts" "${CODE}" 201 take-carts
KEY_CARTS="$(py 'print(j("take-carts")["jira"]["issue_key"])')"
CODE="$(jira_write take-users "{\"signature\":\"${SIG_USERS}\",\"mode\":\"take\"}")"
expect_code "take /api/users" "${CODE}" 201 take-users
KEY_USERS="$(py 'print(j("take-users")["jira"]["issue_key"])')"
ok "${KEY_INVOICES} assigned to Ada as {${FIELD}: ${ADA}}, action todo; ${KEY_CARTS} and ${KEY_USERS} taken"

# After the link: the twin of the /api/orders N+1, which the sync attaches to its action (J4).
step "Post ${K} redundant SELECTs on /api/orders, the twin of its N+1, after its ticket"
post_load twin
SIG_TWIN=""
for _ in $(seq 1 40); do
  SIG_TWIN="$(twin_sig orders)"
  [ -n "${SIG_TWIN}" ] && break
  sleep 0.5
done
[ -n "${SIG_TWIN}" ] || die "the daemon never detected the redundant SELECT on /api/orders"
[ "${SIG_TWIN#*:}" = "${SIG_ORDERS#*:}" ] || die "the redundant SELECT is no twin: ${SIG_TWIN} against ${SIG_ORDERS}"
hub_holds "${SIG_TWIN}" || die "the Hub does not hold ${SIG_TWIN} after 60 s"
py 'f = q("SELECT first_seen_ms FROM findings WHERE signature = ?", sys.argv[2])[0][0]
l = q("SELECT linked_at_ms FROM jira_links WHERE signature = ?", sys.argv[3])[0][0]
e = q("SELECT first_seen_ms FROM findings WHERE signature = ?", sys.argv[4])[0][0]
i = q("SELECT linked_at_ms FROM jira_links WHERE signature = ?", sys.argv[5])[0][0]
assert f > l and e < i, (f, l, e, i)' "${SIG_TWIN}" "${SIG_ORDERS}" "${SIG_TWIN_EARLY}" "${SIG_INVOICES}" \
  || die "the twins are not first seen on the expected side of their N+1's link"
ok "twin ${SIG_TWIN%%:*} of the /api/orders ${SIG_ORDERS%%:*}, first seen after ${KEY_ORDERS} was linked"

# act NAME SIG: the action a saved recap shows on the signature's priority, as JSON, null for none.
act() { py 'r = j(sys.argv[2]); p = next((p for p in r["priorities"] if p.get("signature") == sys.argv[3]), None); print(json.dumps(p and p["action"]))' "$1" "$2"; }

# --- the sync clock ------------------------------------------------------------
# wait_pass MARK WHAT: waits for the first search after MARK, then lets that pass finish its reads,
# writes and comments. Prints the search's status.
wait_pass() {
  local status=""
  for _ in $(seq 1 100); do
    status="$(py 'm = int(sys.argv[2]); s = [e["status"] for e in journal() if e["path"] == sys.argv[3] and e["ts_ms"] > m]
print(s[0] if s else "")' "$1" "${SEARCH_PATH}")"
    [ -n "${status}" ] && { sleep 3; echo "${status}"; return 0; }
    sleep 1
  done
  die "no sync pass within 100 s after the mark ($2)"
}
step "Wait for a sync pass, so every change below lands before the next one"
MARK_0="$(now_ms)"
P0="$(wait_pass "${MARK_0}" "first read")"
[ "${P0}" = 200 ] || die "the first pass's search answered ${P0}"
# The fake answers two issues a page: four keys take two pages, by nextPageToken on Cloud, startAt on Data Center.
PAGES="$(py 'm = int(sys.argv[2]); s = [e["body"] for e in journal() if e["path"] == sys.argv[3] and e["ts_ms"] > m]
print(len(s), s[1].get("nextPageToken") if len(s) > 1 else None, s[1].get("startAt") if len(s) > 1 else None)' "${MARK_0}" "${SEARCH_PATH}")"
case "${FLAVOR} ${PAGES}" in "cloud 2 2 None"|"datacenter 2 None 2") ;; *) die "the first pass paged as '${PAGES}' (pages, nextPageToken, startAt)" ;; esac
curl -fsS "${HUB_URL}/api/recap?period=day" -o "${TMP_DIR}/recap-0.body" || die "GET /api/recap after the first pass"
ok "a pass read the four tickets in two pages of ${SEARCH_PATH} ($([ "${FLAVOR}" = cloud ] && echo nextPageToken || echo startAt) 2)"

# --- the changes in Jira and the forged days ------------------------------------
step "In Jira: ${KEY_INVOICES} in progress, ${KEY_ORDERS} done three days ago, ${KEY_CARTS} moved to SHOP, ${KEY_USERS} deleted"
MARK_A="$(now_ms)"
DONE_MS=$((DONE_DAY * 86400000 + 43200000))
admin category "{\"key\":\"${KEY_INVOICES}\",\"category\":\"indeterminate\"}" >/dev/null
admin category "{\"key\":\"${KEY_ORDERS}\",\"category\":\"done\",\"changed_ms\":${DONE_MS}}" >/dev/null
KEY_MOVED="$(admin move "{\"key\":\"${KEY_CARTS}\",\"project\":\"SHOP\"}" | python3 -c 'import json,sys; print(json.load(sys.stdin)["key"])')"
admin delete "{\"key\":\"${KEY_USERS}\"}" >/dev/null
python3 - "${SIG_ORDERS}" "${CLEAN_DAY}" "${HIT_DAY}" > "${TMP_DIR}/ledger.json" <<'PY'
import json, sys, uuid
sig, clean, hit = sys.argv[1], int(sys.argv[2]), int(sys.argv[3])
def day(d, io):
    return {"day": d, "sealed": True, "gap": False, "overflow_detections": 0, "overflow_extra_io_ops": 0,
            "shed_traces": 0, "ingest_rejected": 0, "sampling_rate": 1.0, "avoidable_gco2": None,
            "avoidable_gco2_low": None, "avoidable_io_ops": io, "total_io_ops": 2 * io}
print(json.dumps({
    "ledger_id": str(uuid.uuid4()), "started_ms": clean * 86_400_000 + 3_600_000,
    "current_day": hit, "oldest_day": clean, "sealed_through": hit, "next_after": None,
    "counts": [{"day": hit, "signature": sig, "detections": 4, "extra_io_ops": 20}],
    "days": [day(clean, 0), day(hit, 20)],
}))
PY
CODE="$(req ledger POST "/api/import/detections?source_id=${SOURCE}" -H "X-API-Key: ${IMPORT_KEY}" \
  -H 'Content-Type: application/json' --data-binary @"${TMP_DIR}/ledger.json")"
case "${CODE}" in 2*) ;; *) die "the ledger import answered ${CODE}: $(head -c 400 "${TMP_DIR}/ledger.body")" ;; esac
ok "${KEY_CARTS} is now ${KEY_MOVED}; day ${CLEAN_DAY} sealed clean, day ${HIT_DAY} sealed with 4 detections (HTTP ${CODE})"

step "Wait for the next pass"
PA="$(wait_pass "${MARK_A}" "pass A")"
[ "${PA}" = 400 ] || die "pass A's first search answered ${PA}, the deleted ${KEY_USERS} should make it a 400"
REC="${TMP_DIR}/recap-a"
curl -fsS "${HUB_URL}/api/recap?period=day" -o "${REC}.body" || die "GET /api/recap after pass A"


# --- J2 ------------------------------------------------------------------------
step "J2 the sync reads indeterminate"
J2="$(py 'a = json.loads(sys.argv[2]); l = a["jira"]; e = a["events"][-1]
checks = {
    "category indeterminate": l["category"] == "indeterminate",
    "status in_progress": a["status"] == "in_progress",
    "read": l["read_at_ms"] is not None,
    "the assignee shown": l["assignee_display"] == "Ada Lovelace",
    "an event by jira:<key>": (e["from"], e["to"], e["by"]) == ("todo", "in_progress", "jira:" + sys.argv[3]),
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' "$(act recap-a "${SIG_INVOICES}")" "${KEY_INVOICES}")"
[ "${J2}" = "ok" ] || die "J2 ${KEY_INVOICES}: ${J2} ($(act recap-a "${SIG_INVOICES}"))"
ok "${KEY_INVOICES}: category indeterminate, action todo to in_progress by jira:${KEY_INVOICES}, assignee Ada Lovelace"

# --- J3 ------------------------------------------------------------------------
step "J3 a done ticket contradicted after the grace gets one comment"
comments_of() { py 'print(json.dumps([text(c) for c in fake()["comments"].get(sys.argv[2], [])]))' "$1"; }
J3="$(py 'a = json.loads(sys.argv[2]); c = json.loads(sys.argv[3])
checks = {
    "status done": a["status"] == "done",
    "done at Jira date": a["done_at_ms"] == int(sys.argv[4]),
    "category done": a["jira"]["category"] == "done",
    "verdict contradicted": a["confirmation"] == "contradicted",
    "one comment": len(c) == 1,
    "contradicted text": len(c) == 1 and c[0].startswith("Still detected on") and "after it was marked done" in c[0],
    "recorded once": q("SELECT verdict FROM jira_comments WHERE issue_key = ?", sys.argv[5]) == [("contradicted",)],
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' \
  "$(act recap-a "${SIG_ORDERS}")" "$(comments_of "${KEY_ORDERS}")" "${DONE_MS}" "${KEY_ORDERS}")"
[ "${J3}" = "ok" ] || die "J3 ${KEY_ORDERS}: ${J3} (action $(act recap-a "${SIG_ORDERS}"), comments $(comments_of "${KEY_ORDERS}"))"
J3_TEXT="$(py 'print(json.loads(sys.argv[2])[0])' "$(comments_of "${KEY_ORDERS}")")"
ok "${KEY_ORDERS} done on day ${DONE_DAY} by Jira's date, grace to day ${CLEAN_DAY}: contradicted, one comment '${J3_TEXT}'"

# --- J4 ------------------------------------------------------------------------
step "J4 the twin seen after the link joins the action, the one seen before stays apart"
J4="$(py 'm = q("SELECT action_signature, reason, attached_by FROM action_members WHERE member_signature = ?", sys.argv[2])
own = q("SELECT count(*) FROM finding_actions WHERE signature = ?", sys.argv[2])[0][0]
links = q("SELECT count(*) FROM jira_links WHERE signature = ?", sys.argv[2])[0][0]
a = json.loads(sys.argv[4])
checks = {
    "a member of /api/orders": m == [(sys.argv[3], "twin", "jira-sync")],
    "no action of its own": own == 0,
    "no ticket of its own": links == 0,
    "the recap shows the action": a is not None and (a.get("jira") or {}).get("issue_key") == sys.argv[5],
    "read only in the recap": a is not None and a.get("member") is True,
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' \
  "${SIG_TWIN}" "${SIG_ORDERS}" "$(act recap-a "${SIG_TWIN}")" "${KEY_ORDERS}")"
[ "${J4}" = "ok" ] || die "J4 ${SIG_TWIN}: ${J4}"
[ "$(py 'print(len(fake()["issues"]))')" = 4 ] || die "J4 a ticket was created for the twin"
CODE="$(jira_write j4-early "{\"signature\":\"${SIG_TWIN_EARLY}\",\"mode\":\"take\"}")"
expect_code "J4 take the twin seen before the link" "${CODE}" 409 j4-early
J4E="$(py 'b = j("j4-early")
checks = {
    "jira_twin_linked": b.get("code") == "jira_twin_linked",
    "the /api/invoices ticket offered": b.get("issue_key") == sys.argv[3],
    "not a member": q("SELECT count(*) FROM action_members WHERE member_signature = ?", sys.argv[2]) == [(0,)],
    "no action of its own": q("SELECT count(*) FROM finding_actions WHERE signature = ?", sys.argv[2]) == [(0,)],
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' "${SIG_TWIN_EARLY}" "${KEY_INVOICES}")"
[ "${J4E}" = "ok" ] || die "J4 ${SIG_TWIN_EARLY}: ${J4E} ($(cat "${TMP_DIR}/j4-early.body"))"
[ "$(py 'print(len(fake()["issues"]))')" = 4 ] || die "J4 the take of the early twin created a ticket"
ok "${SIG_TWIN%%:*} is a member of the /api/orders action (twin, by jira-sync), shows ${KEY_ORDERS} read only, no ticket of its own; the /api/invoices twin seen before ${KEY_INVOICES} stays apart, its take 409 jira_twin_linked offering ${KEY_INVOICES}"

# --- J5 ------------------------------------------------------------------------
step "J5 a moved ticket keeps its link"
J5="$(py 'a = json.loads(sys.argv[2]); l = a["jira"]
alone = [e for e in journal() if e["method"] == "GET" and e["path"].endswith("/issue/" + sys.argv[3]) and e["ts_ms"] > int(sys.argv[6])]
checks = {
    "the new key": l["issue_key"] == sys.argv[4],
    "the new page": l["url"] == sys.argv[5] + "/browse/" + sys.argv[4],
    "linked": l["state"] == "linked",
    "the old key read alone": len(alone) >= 1 and alone[0]["status"] == 200,
    "stored": q("SELECT issue_key, state FROM jira_links WHERE issue_key = ?", sys.argv[4]) == [(sys.argv[4], "linked")],
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' \
  "$(act recap-a "${SIG_CARTS}")" "${KEY_CARTS}" "${KEY_MOVED}" "${JIRA_URL}" "${MARK_A}")"
[ "${J5}" = "ok" ] || die "J5 ${KEY_CARTS}: ${J5} ($(act recap-a "${SIG_CARTS}"))"
ok "${KEY_CARTS} read alone (200), the link follows ${KEY_MOVED}, linked, browse/${KEY_MOVED}"

# --- J6 ------------------------------------------------------------------------
step "J6 a deleted ticket breaks the link"
J6="$(py 'a = json.loads(sys.argv[2]); l = a["jira"]
alone = [e["status"] for e in journal() if e["method"] == "GET" and e["path"].endswith("/issue/" + sys.argv[3]) and e["ts_ms"] > int(sys.argv[4])]
checks = {
    "broken": l["state"] == "broken",
    "status kept": a["status"] == json.loads(sys.argv[5])["status"],
    "the key read alone, 404": alone[:1] == [404],
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' "$(act recap-a "${SIG_USERS}")" "${KEY_USERS}" "${MARK_A}" "$(act recap-0 "${SIG_USERS}")")"
[ "${J6}" = "ok" ] || die "J6 ${KEY_USERS}: ${J6} ($(act recap-a "${SIG_USERS}"))"
J6_STATUS="$(py 'print(json.loads(sys.argv[2])["status"])' "$(act recap-a "${SIG_USERS}")")"
# Broken is manual again: PATCH is no longer refused with action_linked.
CODE="$(req j6-patch PATCH /api/actions -H 'Content-Type: application/json' -H "X-Forwarded-User: ${OWNER}" \
  --data "{\"signature\":\"${SIG_USERS}\",\"take\":true}")"
expect_code "J6 PATCH the broken action" "${CODE}" 200 j6-patch
CODE="$(req j2-patch PATCH /api/actions -H 'Content-Type: application/json' -H "X-Forwarded-User: ${OWNER}" \
  --data "{\"signature\":\"${SIG_INVOICES}\",\"take\":true}")"
expect_code "J6 PATCH a linked action" "${CODE}" 409 j2-patch
py 'assert j("j2-patch")["code"] == "action_linked", j("j2-patch")' || die "J6 the linked PATCH: $(cat "${TMP_DIR}/j2-patch.body")"
ok "the batch search 400, ${KEY_USERS} read alone 404, link broken, status ${J6_STATUS} kept; PATCH take 200 on it, 409 action_linked on a linked one"

# --- J3, the next pass -----------------------------------------------------------
step "J3 no second comment at the next pass"
PB="$(wait_pass "$(now_ms)" "pass B")"
[ "${PB}" = 200 ] || die "pass B's search answered ${PB}"
[ "$(py 'print(len(fake()["comments"].get(sys.argv[2], [])))' "${KEY_ORDERS}")" = 1 ] \
  || die "J3 ${KEY_ORDERS} holds $(comments_of "${KEY_ORDERS}") after pass B"
J5B="$(py 'print(sum(1 for e in journal() if e["path"].endswith("/issue/" + sys.argv[2]) and e["method"] == "GET"))' "${KEY_CARTS}")"
ok "pass B (search ${PB}): still one comment on ${KEY_ORDERS}; ${KEY_CARTS} read alone ${J5B} time(s) in all, the batch now asks ${KEY_MOVED}"

# --- J8 ------------------------------------------------------------------------
step "J8 Resume opens a related ticket"
CODE="$(jira_write j8 "{\"signature\":\"${SIG_ORDERS}\",\"mode\":\"resume\"}")"
expect_code "J8 resume /api/orders" "${CODE}" 201 j8
KEY_RESUMED="$(py 'a = j("j8"); l = a["jira"]
assert a["status"] == "todo", a
assert l["state"] == "linked" and l["issue_key"] != sys.argv[2] and l["issue_key"].startswith("OPS-"), l
print(l["issue_key"])' "${KEY_ORDERS}")" || die "J8 the answer: $(cat "${TMP_DIR}/j8.body")"
J8="$(py 'f = fake(); i = f["issues"][sys.argv[3]]["fields"]
links = [e for e in journal() if e["path"].endswith("/issueLink")]
checks = {
    "one Relates link, new to old": f["links"] == [{"type": "Relates", "inward": sys.argv[3], "outward": sys.argv[2]}],
    "the link call": len(links) == 1 and links[0]["status"] == 201 and links[0]["body"]["type"] == {"name": "Relates"},
    "the text names the old key": "This ticket resumes " + sys.argv[2] in text(i["description"]),
    "stored": q("SELECT issue_key, state FROM jira_links WHERE signature = ?", sys.argv[4]) == [(sys.argv[3], "linked")],
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' "${KEY_ORDERS}" "${KEY_RESUMED}" "${SIG_ORDERS}")"
[ "${J8}" = "ok" ] || die "J8 ${KEY_RESUMED}: ${J8}"
ok "201 ${KEY_RESUMED}, action todo, linked; Relates ${KEY_RESUMED} to ${KEY_ORDERS}; its text: 'This ticket resumes ${KEY_ORDERS}'"

# --- J7 ------------------------------------------------------------------------
step "J7 an expired token changes nothing"
CODE="$(req st0 GET /api/status)"
expect_code "GET /api/status" "${CODE}" 200 st0
LAST_OK="$(py 'print(j("st0")["jira"]["last_success_at_ms"])')"
[ "$(py 'print(j("st0")["jira"]["last_error"])')" = None ] || die "J7 a failure stands before the token expires: $(cat "${TMP_DIR}/st0.body")"
MARK_C="$(now_ms)"
admin token '{"state":"expired"}' >/dev/null
admin category "{\"key\":\"${KEY_INVOICES}\",\"category\":\"done\"}" >/dev/null
PC="$(wait_pass "${MARK_C}" "pass C")"
[ "${PC}" = 401 ] || die "pass C's search answered ${PC}, want 401"
curl -fsS "${HUB_URL}/api/recap?period=day" -o "${TMP_DIR}/recap-c.body" || die "GET /api/recap after pass C"
CODE="$(req st1 GET /api/status)"
expect_code "GET /api/status" "${CODE}" 200 st1
ISSUES_BEFORE="$(py 'print(len(fake()["issues"]))')"
CODE="$(jira_write j7-take "{\"signature\":\"${SIG_ITEMS}\",\"mode\":\"take\"}")"
expect_code "J7 take under an expired token" "${CODE}" 502 j7-take
J7="$(py 'a = json.loads(sys.argv[2]); s = j("st1")["jira"]
checks = {
    "status kept": a["status"] == "in_progress" and a["jira"]["category"] == "indeterminate",
    "last_error": s["last_error"] == "jira_unauthorized",
    "last success kept": s["last_success_at_ms"] == int(sys.argv[3]),
    "the take 502": j("j7-take")["code"] == "jira_unauthorized",
    "no ticket": len(fake()["issues"]) == int(sys.argv[4]),
    "no action written": q("SELECT count(*) FROM finding_actions WHERE signature = ?", sys.argv[5]) == [(0,)],
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' \
  "$(act recap-c "${SIG_INVOICES}")" "${LAST_OK}" "${ISSUES_BEFORE}" "${SIG_ITEMS}")"
[ "${J7}" = "ok" ] || die "J7 under a 401: ${J7} (status $(cat "${TMP_DIR}/st1.body"))"
warnings() { grep -c "\[$1\]" "${TMP_DIR}/hub.log" || true; }
PD="$(wait_pass "$(now_ms)" "pass D")"
[ "${PD}" = 401 ] || die "pass D's search answered ${PD}, want 401"
[ "$(warnings 2701)" = 1 ] || die "J7 ${TMP_DIR}/hub.log holds $(warnings 2701) warnings 2701 over two refused passes, want 1"
ok "passes C and D 401: ${KEY_INVOICES} still in_progress though done in Jira, last_error jira_unauthorized, last success kept; take 502 jira_unauthorized, no ticket, no action; one warning 2701"

step "J7 a valid token again"
admin token '{"state":"valid"}' >/dev/null
PE="$(wait_pass "$(now_ms)" "pass E")"
[ "${PE}" = 200 ] || die "pass E's search answered ${PE}"
curl -fsS "${HUB_URL}/api/recap?period=day" -o "${TMP_DIR}/recap-e.body" || die "GET /api/recap after pass E"
CODE="$(req st2 GET /api/status)"
expect_code "GET /api/status" "${CODE}" 200 st2
J7E="$(py 'a = json.loads(sys.argv[2]); s = j("st2")["jira"]
checks = {
    "the status follows": a["status"] == "done" and a["jira"]["category"] == "done",
    "no error": s["last_error"] is None,
    "a new success": s["last_success_at_ms"] > int(sys.argv[3]),
}
print("; ".join(k for k, v in checks.items() if not v) or "ok")' "$(act recap-e "${SIG_INVOICES}")" "${LAST_OK}")"
[ "${J7E}" = "ok" ] || die "J7 after the token: ${J7E} ($(cat "${TMP_DIR}/st2.body"))"
[ "$(warnings 2702)" = 1 ] || die "J7 ${TMP_DIR}/hub.log holds $(warnings 2702) events 2702, want 1"
# The token never leaves the Hub but in the Authorization header.
LEAKS="$(grep -rlF "${JIRA_TOKEN}" "${TMP_DIR}" --exclude=jira.token || true)"
[ -z "${LEAKS}" ] || die "J7 the token is written in ${LEAKS}"
[ "$(py 'print(sorted({e["auth"] for e in journal()}))')" = "['${SCHEME}']" ] \
  || die "J7 the Hub sent another auth scheme than ${SCHEME}: $(py 'print(sorted({str(e["auth"]) for e in journal()}))')"
ok "pass E 200: ${KEY_INVOICES} done, last_error null, one event 2702; the token in no log, answer or journal line, every call ${SCHEME}"

CALLS="$(py 'print(len(journal()))')"
{
  echo "## ${FLAVOR} (Hub:Jira:Flavor ${HUB_FLAVOR}, rest/api/${API}, ${SCHEME})"
  echo ""
  echo "- Daemon: ${PERF_SENTINEL_LOCAL_BIN} (${BIN_VERSION})"
  echo "- Hub: ${HUB_DLL} (${HUB_VERSION})"
  echo "- Today ${TODAY} (UTC days), J3 ticket done on day ${DONE_DAY}, grace 1 day; ${CALLS} calls to Jira"
  echo ""
  echo "| id | check | result |"
  echo "|---|---|---|"
  echo "| J1 | Take creates a ticket | 201 ${KEY_ORDERS}, one Task in OPS, label perf-sentinel, carbon \"${CARBON_TEXT:-none}\"; second take 409 action_linked |"
  echo "| J2 | indeterminate read | ${KEY_INVOICES} (assigned to Ada) todo to in_progress by jira:${KEY_INVOICES} |"
  echo "| J3 | one contradicted comment after the grace | ${KEY_ORDERS}: '${J3_TEXT}', none at the next pass |"
  echo "| J4 | a twin seen after the link joins, one seen before does not | ${SIG_TWIN%%:*} member of the /api/orders action, by jira-sync; the /api/invoices twin apart, take 409 jira_twin_linked |"
  echo "| J5 | a moved ticket keeps its link | ${KEY_CARTS} to ${KEY_MOVED}, linked |"
  echo "| J6 | a deleted ticket breaks the link | ${KEY_USERS} broken, status kept, PATCH allowed |"
  echo "| J7 | a refused token changes nothing | jira_unauthorized in /api/status, take 502, one 2701, recovery 2702, token in no file |"
  echo "| J8 | Resume creates a related ticket | ${KEY_RESUMED} Relates ${KEY_ORDERS}, action todo |"
  echo ""
  echo "Checks: ${CHECKS}"
} > "${FREPORT}"
color_green "PASS [${FLAVOR}], ${CHECKS} checks"
