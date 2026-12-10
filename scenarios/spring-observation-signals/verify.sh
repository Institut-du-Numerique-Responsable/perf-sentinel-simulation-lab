#!/usr/bin/env bash
# spring-observation-signals: a Spring Boot 4 service traced through Micrometer
# Observation, no agent, against what perf-sentinel 0.53.0 reads from it: the
# `uri` template of an outbound call (#314), the pause rule of the N+1 window
# (#317), Hibernate table aliases as an ORM signal (#316), Spring PRODUCER
# spans without messaging.system and listener CONSUMER spans as entry points
# (#315).
#
# Assertions (see README.md):
#   B0  the three fixture jars build (http otlp, http zipkin, messaging).
#   S1  the HTTP capture holds 6 CLIENT spans uri=/api/users/{name}/access and
#       16 uri=/api/slow/{id}, none with url.template.
#   H1  #314: n_plus_one_http GET localhost/api/users/{name}/access x6, 6
#       distinct params, on OTLP and Zipkin, one signature.
#   H2  #317: n_plus_one_http GET localhost/api/slow/{id} x16 at the default
#       window_duration_ms, though the loop lasts longer than the window.
#   H3  #316: the warm Hibernate lazy-load loop under /batch is n_plus_one_sql
#       with suggested_fix java_jpa on OTLP, and no redundant_sql.
#   S2  the messaging capture holds PRODUCER and CONSUMER spans with no
#       messaging.system: Pulsar 7 and 6, Rabbit 9 and 6, JMS 6 and 6,
#       Spring Integration 6 and 6.
#   M1  #315 publish: n_plus_one_messaging `pulsar orders`, `rabbitmq orders-q`
#       and `unknown orders-jms`, x6 each, and no event from the Spring
#       Integration channel sends.
#   M2  #315 listener in the publishing service: each listener's SQL keeps the
#       publishing route /batch.
#   M3  #315 listener in its own service: the consumer service's SQL findings
#       name `pulsar persistent://public/default/orders`, `rabbitmq orders-q`
#       and `unknown orders-jms`.
#   D1  the daemon, fed by the HTTP app over OTLP HTTP, reports H1 and H2 under
#       the batch signatures.
#
# Self-contained: no cluster. Needs the local release binary, JDK 25, Maven,
# python3 and Docker (a throwaway Pulsar and RabbitMQ, Artemis is embedded).
set -uo pipefail

SCENARIO="spring-observation-signals"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
CENSUS="${SCRIPT_DIR}/fixtures/census.py"

PERF_SENTINEL_REPO_PATH="${PERF_SENTINEL_REPO_PATH:-${HOME}/RustroverProjects/perf-sentinel}"
PERF_SENTINEL_LOCAL_BIN="${PERF_SENTINEL_LOCAL_BIN:-${PERF_SENTINEL_REPO_PATH}/target/release/perf-sentinel}"
PULSAR_IMAGE="${PULSAR_IMAGE:-apachepulsar/pulsar:4.2.5}"
RABBIT_IMAGE="${RABBIT_IMAGE:-rabbitmq:4.4.1-alpine}"
PULSAR_CONTAINER="sos-pulsar"
RABBIT_CONTAINER="sos-rabbit"
# Pulsar standalone advertises localhost:6650, so that port is mapped 1:1, and
# so is 5672 to keep application.properties free of overrides.
PULSAR_ADMIN="${PULSAR_ADMIN:-18080}"
CAPTURE_GRPC="${CAPTURE_GRPC:-15617}"
CAPTURE_HTTP="${CAPTURE_HTTP:-15618}"
DAEMON_HTTP="${DAEMON_HTTP:-15620}"
DAEMON_GRPC="${DAEMON_GRPC:-15621}"
ZIPKIN_PORT="${ZIPKIN_PORT:-19611}"
ARTEMIS_PORT="${ARTEMIS_PORT:-61626}"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
die()  { color_red   "    error: $*"; cat "${REPORT}" 2>/dev/null || true; exit 1; }

FAILS=0
declare -a SUMMARY
record() { SUMMARY+=("$1|$2"); }
assert_pass() { ok "$2"; record "$1" "PASS — $2"; }
assert_fail() { color_red "    FAIL: $2"; FAILS=$((FAILS + 1)); record "$1" "FAIL — $2"; }

BG_PIDS=()
cleanup() {
  for p in "${BG_PIDS[@]:-}"; do [ -n "$p" ] && kill "$p" 2>/dev/null; done
  docker rm -f "${PULSAR_CONTAINER}" "${RABBIT_CONTAINER}" >/dev/null 2>&1 || true
}
trap cleanup EXIT

[ -x "${PERF_SENTINEL_LOCAL_BIN}" ] || die "no local binary at ${PERF_SENTINEL_LOCAL_BIN} (cargo build --release)"
for tool in java mvn python3 docker curl; do
  command -v "$tool" >/dev/null || die "$tool not found"
done
BIN_VERSION="$("${PERF_SENTINEL_LOCAL_BIN}" --version | awk '{print $2}')"
step "binary under test: ${PERF_SENTINEL_LOCAL_BIN} (${BIN_VERSION})"

rm -rf "${TMP_DIR}"
mkdir -p "${TMP_DIR}"
cp -R "${SCRIPT_DIR}/fixtures" "${TMP_DIR}/project"

# analyze_rows <file> <leg>: analyze at the default config into
# <leg>-analyze.json, one census row per finding in <leg>.rows (type, service,
# endpoint, template, occ, distinct, window_ms, fix, signature).
analyze_rows() {
  "${PERF_SENTINEL_LOCAL_BIN}" analyze --input "$1" --format json --no-acknowledgments \
    > "${TMP_DIR}/$2-analyze.json" 2> "${TMP_DIR}/$2-analyze.err"
  python3 "${CENSUS}" findings "${TMP_DIR}/$2-analyze.json" > "${TMP_DIR}/$2.rows"
}

# row <leg> <type> <template> [service]: the first matching census row.
row() {
  awk -F'\t' -v t="$2" -v tpl="$3" -v svc="${4:-}" \
    '$1 == t && $4 == tpl && (svc == "" || $2 == svc) { print; exit }' "${TMP_DIR}/$1.rows"
}
col() { cut -f"$1"; }

USERS='GET localhost/api/users/{name}/access'
SLOW='GET localhost/api/slow/{id}'
LAZY='select b1_0.author_id,b1_0.id,b1_0.title from book b1_0 where b1_0.author_id=?'

# =============================================================================
step "B0: build the http (otlp, zipkin) and messaging jars"
if (cd "${TMP_DIR}/project/http" && mvn -q -DskipTests package > "${TMP_DIR}/build-otlp.log" 2>&1 \
      && cp target/micrometer-shapes-1.0.0-SNAPSHOT.jar "${TMP_DIR}/http-otlp.jar" \
      && mvn -q -Pzipkin -P'!otlp' -DskipTests clean package > "${TMP_DIR}/build-zipkin.log" 2>&1 \
      && cp target/micrometer-shapes-1.0.0-SNAPSHOT.jar "${TMP_DIR}/http-zipkin.jar") \
   && (cd "${TMP_DIR}/project/messaging" && mvn -q -DskipTests package > "${TMP_DIR}/build-messaging.log" 2>&1 \
      && cp target/messaging-shapes-1.0.0-SNAPSHOT.jar "${TMP_DIR}/messaging.jar"); then
  assert_pass "B0" "three jars built"
else
  assert_fail "B0" "maven build failed, see ${TMP_DIR}/build-*.log"
  die "cannot go on without the fixtures"
fi

# =============================================================================
step "H: the HTTP app over OTLP (perf-sentinel capture) and Zipkin (Brave bridge)"
"${PERF_SENTINEL_LOCAL_BIN}" capture -o "${TMP_DIR}/http.ndjson" \
  --listen-port-grpc "${CAPTURE_GRPC}" --listen-port-http "${CAPTURE_HTTP}" -- \
  java -jar "${TMP_DIR}/http-otlp.jar" \
  --management.opentelemetry.tracing.export.otlp.endpoint="http://127.0.0.1:${CAPTURE_HTTP}/v1/traces" \
  > "${TMP_DIR}/http-otlp-run.log" 2>&1 || die "OTLP capture failed, see ${TMP_DIR}/http-otlp-run.log"
python3 "${SCRIPT_DIR}/fixtures/zipkin-sink.py" "${ZIPKIN_PORT}" "${TMP_DIR}/zipkin.json" &
BG_PIDS+=($!); disown "$!"
sleep 1
java -jar "${TMP_DIR}/http-zipkin.jar" \
  --management.tracing.export.zipkin.endpoint="http://127.0.0.1:${ZIPKIN_PORT}/api/v2/spans" \
  > "${TMP_DIR}/http-zipkin-run.log" 2>&1 || die "Zipkin run failed, see ${TMP_DIR}/http-zipkin-run.log"
sleep 1
[ -s "${TMP_DIR}/zipkin.json" ] || die "the Zipkin sink received nothing"

got="$(python3 "${CENSUS}" shape "${TMP_DIR}/http.ndjson" | grep -E 'users|slow')"
if [ "${got}" = $'client uri /api/slow/{id}\t16\nclient uri /api/users/{name}/access\t6' ]; then
  assert_pass "S1" "6 CLIENT spans uri=/api/users/{name}/access, 16 uri=/api/slow/{id}, no url.template"
else
  assert_fail "S1" "client uri census: $(echo "${got}" | tr '\t\n' ' ;')"
fi

analyze_rows "${TMP_DIR}/http.ndjson" otlp
analyze_rows "${TMP_DIR}/zipkin.json" zipkin

o="$(row otlp n_plus_one_http "${USERS}")"
z="$(row zipkin n_plus_one_http "${USERS}")"
if [ -n "${o}" ] && [ "$(echo "${o}" | col 3,5,6)" = $'/batch\t6\t6' ] \
    && [ -n "${z}" ] && [ "$(echo "${z}" | col 3,5,6)" = $'/batch\t6\t6' ] \
    && [ "$(echo "${o}" | col 9)" = "$(echo "${z}" | col 9)" ]; then
  assert_pass "H1" "#314 n_plus_one_http ${USERS} x6, 6 distinct, OTLP and Zipkin under $(echo "${o}" | col 9)"
else
  assert_fail "H1" "#314 ${USERS}: OTLP [$(echo "${o}" | col 1,3,5,6,9 | tr '\t' ' ')] Zipkin [$(echo "${z}" | col 1,3,5,6,9 | tr '\t' ' ')]"
fi

o="$(row otlp n_plus_one_http "${SLOW}")"
z="$(row zipkin n_plus_one_http "${SLOW}")"
window="$(python3 -c "import json; print(json.load(open('${TMP_DIR}/otlp-analyze.json'))['detection_config']['window_ms'])" 2>/dev/null)"
if [ -n "${o}" ] && [ "$(echo "${o}" | col 5,6)" = $'16\t16' ] && [ "$(echo "${o}" | col 7)" -gt "${window:-500}" ] \
    && [ -n "${z}" ] && [ "$(echo "${z}" | col 5)" = "16" ]; then
  assert_pass "H2" "#317 n_plus_one_http ${SLOW} x16 on OTLP and Zipkin, the loop spans $(echo "${o}" | col 7) ms over a ${window} ms window"
else
  assert_fail "H2" "#317 ${SLOW} (window ${window:-?} ms): OTLP [$(echo "${o}" | col 1,5,6,7 | tr '\t' ' ')] Zipkin [$(echo "${z}" | col 1,5,6,7 | tr '\t' ' ')], types on that template: $(awk -F'\t' -v t="${SLOW}" '$4 == t { printf "%s ", $1 }' "${TMP_DIR}/otlp.rows")"
fi

o="$(awk -F'\t' -v t="${LAZY}" '$1 == "n_plus_one_sql" && $4 == t && $3 == "/batch"' "${TMP_DIR}/otlp.rows" | head -1)"
red="$(awk -F'\t' -v t="${LAZY}" '$1 == "redundant_sql" && $4 == t && $3 == "/batch"' "${TMP_DIR}/otlp.rows")"
if [ -n "${o}" ] && [ "$(echo "${o}" | col 8)" = "java_jpa" ] && [ -z "${red}" ]; then
  assert_pass "H3" "#316 warm lazy-load loop under /batch: n_plus_one_sql x$(echo "${o}" | col 5), suggested_fix java_jpa, no redundant_sql"
else
  assert_fail "H3" "#316 lazy-load loop under /batch: $(awk -F'\t' -v t="${LAZY}" '$4 == t && $3 == "/batch" { printf "%s (%s) ", $1, $8 }' "${TMP_DIR}/otlp.rows")"
fi

# =============================================================================
step "M: brokers ${PULSAR_IMAGE} and ${RABBIT_IMAGE}"
docker rm -f "${PULSAR_CONTAINER}" "${RABBIT_CONTAINER}" >/dev/null 2>&1 || true
docker run -d --name "${PULSAR_CONTAINER}" -p 127.0.0.1:6650:6650 -p "127.0.0.1:${PULSAR_ADMIN}:8080" \
  "${PULSAR_IMAGE}" bin/pulsar standalone > /dev/null || die "cannot start ${PULSAR_IMAGE}"
docker run -d --name "${RABBIT_CONTAINER}" -p 127.0.0.1:5672:5672 "${RABBIT_IMAGE}" > /dev/null \
  || die "cannot start ${RABBIT_IMAGE}"
ready=0
for _ in $(seq 120); do
  if curl -sf -o /dev/null "http://127.0.0.1:${PULSAR_ADMIN}/admin/v2/clusters" \
      && docker exec "${RABBIT_CONTAINER}" rabbitmq-diagnostics -q check_port_connectivity > /dev/null 2>&1; then
    ready=1; break
  fi
  sleep 1
done
[ "${ready}" = 1 ] || die "the brokers never became ready"

MSG_ARGS=(--spring.pulsar.admin.service-url="http://localhost:${PULSAR_ADMIN}")

step "M: one service publishes and listens"
"${PERF_SENTINEL_LOCAL_BIN}" capture -o "${TMP_DIR}/msg-one.ndjson" \
  --listen-port-grpc "${CAPTURE_GRPC}" --listen-port-http "${CAPTURE_HTTP}" -- \
  java -jar "${TMP_DIR}/messaging.jar" "${MSG_ARGS[@]}" \
  --management.opentelemetry.tracing.export.otlp.endpoint="http://127.0.0.1:${CAPTURE_HTTP}/v1/traces" \
  > "${TMP_DIR}/msg-one-run.log" 2>&1 || die "messaging capture failed, see ${TMP_DIR}/msg-one-run.log"
grep -q 'listeners done: true' "${TMP_DIR}/msg-one-run.log" || die "the listeners did not consume the 18 messages, see ${TMP_DIR}/msg-one-run.log"

got="$(python3 "${CENSUS}" shape "${TMP_DIR}/msg-one.ndjson" | grep -E '^(producer|consumer)')"
want=$'consumer integration\t6\nconsumer jms\t6\nconsumer pulsar\t6\nconsumer rabbit\t6\nproducer integration\t6\nproducer jms\t6\nproducer pulsar\t7\nproducer rabbit\t9'
if [ "${got}" = "${want}" ]; then
  assert_pass "S2" "no messaging.system on 28 PRODUCER and 24 CONSUMER spans (Pulsar, Rabbit, JMS, Integration)"
else
  assert_fail "S2" "producer/consumer census: $(echo "${got}" | tr '\t\n' ' ;')"
fi

analyze_rows "${TMP_DIR}/msg-one.ndjson" msg-one
got="$(awk -F'\t' '$1 == "n_plus_one_messaging" { print $4 "\t" $5 }' "${TMP_DIR}/msg-one.rows" | sort)"
# The trace holds 22 publishes (Integration excluded) and 18 listener queries.
events="$(python3 -c "import json; print(json.load(open('${TMP_DIR}/msg-one-analyze.json'))['analysis']['events_processed'])" 2>/dev/null)"
if [ "${got}" = $'pulsar orders\t6\nrabbitmq orders-q\t6\nunknown orders-jms\t6' ] && [ "${events}" = "40" ] \
    && ! grep -q 'ordersChannel' "${TMP_DIR}/msg-one-analyze.json"; then
  assert_pass "M1" "#315 n_plus_one_messaging pulsar orders, rabbitmq orders-q, unknown orders-jms x6, 40 events, no ordersChannel"
else
  assert_fail "M1" "#315 publish: n_plus_one_messaging [$(echo "${got}" | tr '\t\n' ' ;')], events ${events:-?}, ordersChannel mentions $(grep -c 'ordersChannel' "${TMP_DIR}/msg-one-analyze.json")"
fi

# listener_endpoints <leg> [service]: one "template -> endpoint" per listener SQL finding.
listener_endpoints() {
  awk -F'\t' -v svc="${2:-}" '$1 ~ /_sql$/ && $4 ~ / FROM orders WHERE id = \?$/ && (svc == "" || $2 == svc) { print $4 " -> " $3 }' \
    "${TMP_DIR}/$1.rows" | sort
}
got="$(listener_endpoints msg-one)"
want=$'SELECT COUNT(*) FROM orders WHERE id = ? -> /batch\nSELECT id FROM orders WHERE id = ? -> /batch\nSELECT status FROM orders WHERE id = ? -> /batch'
if [ "${got}" = "${want}" ]; then
  assert_pass "M2" "#315 listeners in the publishing service keep the publishing route /batch"
else
  assert_fail "M2" "#315 listener SQL endpoints: $(echo "${got}" | tr '\n' ';')"
fi

step "M: a consumer service and a publisher service"
cat > "${TMP_DIR}/two-services.sh" <<'EOF'
#!/usr/bin/env bash
# The consumer starts first: it hosts the Artemis broker the publisher's
# JmsTemplate connects to over TCP.
set -u
EP="$1"; JAR="$2"; DIR="$3"; ARTEMIS="$4"; shift 4
java -jar "${JAR}" "$@" --spring.application.name=orders-consumer --lab.publish=false --lab.artemis-port="${ARTEMIS}" \
  --management.opentelemetry.tracing.export.otlp.endpoint="${EP}" > "${DIR}/consumer-run.log" 2>&1 &
c=$!
for _ in $(seq 120); do grep -q 'lab: consumer ready' "${DIR}/consumer-run.log" && break; sleep 0.5; done
java -jar "${JAR}" "$@" --spring.application.name=orders-publisher --lab.listen=false \
  --spring.artemis.mode=native --spring.artemis.broker-url="tcp://127.0.0.1:${ARTEMIS}" \
  --management.opentelemetry.tracing.export.otlp.endpoint="${EP}" > "${DIR}/publisher-run.log" 2>&1
p=$?
wait "${c}"
exit $(( p + $? ))
EOF
"${PERF_SENTINEL_LOCAL_BIN}" capture -o "${TMP_DIR}/msg-two.ndjson" \
  --listen-port-grpc "${CAPTURE_GRPC}" --listen-port-http "${CAPTURE_HTTP}" -- \
  bash "${TMP_DIR}/two-services.sh" "http://127.0.0.1:${CAPTURE_HTTP}/v1/traces" "${TMP_DIR}/messaging.jar" \
  "${TMP_DIR}" "${ARTEMIS_PORT}" "${MSG_ARGS[@]}" \
  > "${TMP_DIR}/msg-two-run.log" 2>&1 || die "two-service capture failed, see ${TMP_DIR}/{consumer,publisher}-run.log"
grep -q 'listeners done: true' "${TMP_DIR}/consumer-run.log" || die "the consumer service did not get the 18 messages"

analyze_rows "${TMP_DIR}/msg-two.ndjson" msg-two
got="$(listener_endpoints msg-two orders-consumer)"
want=$'SELECT COUNT(*) FROM orders WHERE id = ? -> unknown orders-jms\nSELECT id FROM orders WHERE id = ? -> rabbitmq orders-q\nSELECT status FROM orders WHERE id = ? -> pulsar persistent://public/default/orders'
if [ "${got}" = "${want}" ]; then
  assert_pass "M3" "#315 listeners in their own service name pulsar persistent://public/default/orders, rabbitmq orders-q, unknown orders-jms"
else
  assert_fail "M3" "#315 consumer-service SQL endpoints: $(echo "${got}" | tr '\n' ';')"
fi
docker rm -f "${PULSAR_CONTAINER}" "${RABBIT_CONTAINER}" >/dev/null 2>&1 || true

# =============================================================================
step "D: the HTTP app exports straight to the daemon's OTLP receiver"
printf '[daemon]\ntrace_ttl_ms = 2000\n' > "${TMP_DIR}/watch.toml"
"${PERF_SENTINEL_LOCAL_BIN}" watch -c "${TMP_DIR}/watch.toml" \
  --listen-port-http "${DAEMON_HTTP}" --listen-port-grpc "${DAEMON_GRPC}" > "${TMP_DIR}/watch.log" 2>&1 &
BG_PIDS+=($!); disown "$!"
for _ in $(seq 40); do curl -sf "http://127.0.0.1:${DAEMON_HTTP}/health" > /dev/null && break; sleep 0.5; done
java -jar "${TMP_DIR}/http-otlp.jar" \
  --management.opentelemetry.tracing.export.otlp.endpoint="http://127.0.0.1:${DAEMON_HTTP}/v1/traces" \
  > "${TMP_DIR}/daemon-run.log" 2>&1 || die "daemon run failed, see ${TMP_DIR}/daemon-run.log"
want="$(printf '%s\n%s' "$(row otlp n_plus_one_http "${SLOW}" | col 4,5,9)" "$(row otlp n_plus_one_http "${USERS}" | col 4,5,9)")"
got=""
for _ in $(seq 30); do
  curl -sf "http://127.0.0.1:${DAEMON_HTTP}/api/findings" > "${TMP_DIR}/D-findings.json" \
    && python3 "${CENSUS}" findings "${TMP_DIR}/D-findings.json" > "${TMP_DIR}/D.rows" 2>/dev/null
  got="$(awk -F'\t' '$1 == "n_plus_one_http" { print $4 "\t" $5 "\t" $9 }' "${TMP_DIR}/D.rows" 2>/dev/null | sort -u)"
  [ "$(echo "${got}" | grep -c .)" -ge 2 ] && break
  sleep 1
done
if [ "${got}" = "${want}" ] && [ "$(echo "${got}" | grep -c .)" = 2 ]; then
  assert_pass "D1" "daemon ${BIN_VERSION}: n_plus_one_http users/{name} x6 and slow/{id} x16 under the batch signatures"
else
  assert_fail "D1" "daemon n_plus_one_http: [$(echo "${got}" | tr '\t\n' ' ;')], batch: [$(echo "${want}" | tr '\t\n' ' ;')]"
fi

# =============================================================================
verdict=$([ "${FAILS}" -eq 0 ] && echo PASS || echo FAIL)
{
  echo "# Scenario: ${SCENARIO}"
  echo ""
  echo "A Spring Boot 4 service traced through Micrometer Observation, its HTTP"
  echo "loops, Hibernate lazy loads, publishes and listeners, read by perf-sentinel ${BIN_VERSION}."
  echo ""
  echo "| assertion | result |"
  echo "|---|---|"
  for r in "${SUMMARY[@]}"; do
    printf "| %s | %s |\n" "${r%%|*}" "${r#*|}"
  done
  echo ""
  echo "Verdict: **${verdict}**"
} > "${REPORT}"

if [ "${verdict}" = "PASS" ]; then
  color_green "PASS — report at ${REPORT}"
else
  die "FAIL (${FAILS} assertion(s)) — report at ${REPORT}"
fi
