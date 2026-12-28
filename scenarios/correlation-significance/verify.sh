#!/usr/bin/env bash
# correlation-significance: the 0.52.0 correlator publishes a pair only when
# a stratified event-coincidence test says it beats chance.
#
# Until 0.51 a pair was published once it reached min_co_occurrences and its
# trigger rate min_confidence (default 0.7). 0.52.0 tests every candidate
# against the count expected if source and target were independent, inside
# 30 s strata, adjusts the p-values over the family (Benjamini-Hochberg by
# default) and publishes q <= fdr_alpha. Each pair gains
# expected_co_occurrences, lift, p_value, q_value and approximate, and a
# burst of sources closer than lag_threshold_ms counts once.
#
# Each corpus goes in one OTLP request with its trace ids in event-time
# order, which is the order the daemon hands findings to the correlator
# (send_corpus.py), except Q6's, so every count below is exact:
#
#   Q1  A coupled pair, A then B 500 ms later in 16 slots, is published with
#       q_value <= 0.05, lift > 1, approximate false, and lift equal to
#       co_occurrence_count / expected_co_occurrences.
#   Q2  Independent E and F that share a traffic peak (10 of each inside the
#       same 60 s, one per stratum elsewhere) are not published, either way.
#       The floor min_confidence = 0 lets the count alone publish them on
#       0.51, so the leg isolates the q-value gate.
#   Q3  C repeats each source 4 times 300 ms apart, below the 2 s lag: C -> D
#       counts 16 co-occurrences and 16 sources out of 64 C findings, the
#       same as A -> B, so K does not grow with the burst size.
#   Q4  /api/config shows correlation_fdr_alpha 0.05 and
#       correlation_fdr_method "bh" by default, and the values a TOML sets.
#   Q5  A TOML that sets min_confidence logs the deprecation and still starts,
#       and a lag above 15 s and a window above 60 min are warned about.
#   Q6  Trace ids in reverse event-time order: the bursts of Q3 still count
#       16, and a flow of one G per second for 12 s, in 8 strata, counts 6
#       sources per flow. 0.58.2 compared with the latest source only and
#       counts nearly every finding.
#
# Self-contained: local release binary, python3 with opentelemetry-proto,
# curl. No cluster, no Docker, about half a minute. Point
# PERF_SENTINEL_LOCAL_BIN at an older build for a control run.
set -uo pipefail

SCENARIO="correlation-significance"
SCENARIO_DIR="$(cd "$(dirname "$0")" && pwd)"
LAB_ROOT="$(cd "${SCENARIO_DIR}/../.." && pwd)"
SEND="${SCENARIO_DIR}/send_corpus.py"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
PERF_SENTINEL_REPO_PATH="${PERF_SENTINEL_REPO_PATH:-${HOME}/RustroverProjects/perf-sentinel}"
PERF_SENTINEL_LOCAL_BIN="${PERF_SENTINEL_LOCAL_BIN:-${PERF_SENTINEL_REPO_PATH}/target/release/perf-sentinel}"
BIN="${PERF_SENTINEL_LOCAL_BIN}"

DAEMON_HTTP_PORT="${CSIG_DAEMON_HTTP_PORT:-14861}"
DAEMON_GRPC_PORT="${CSIG_DAEMON_GRPC_PORT:-14862}"
DAEMON_URL="http://127.0.0.1:${DAEMON_HTTP_PORT}"

SLOTS=16
BURST=4

rm -rf "${TMP_DIR}"
mkdir -p "${TMP_DIR}"
rm -f "${REPORT}"

color_blue()  { printf '\033[34m%s\033[0m\n' "$*"; }
color_green() { printf '\033[32m%s\033[0m\n' "$*"; }
color_red()   { printf '\033[31m%s\033[0m\n' "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
die()  { color_red "    error: $*"; exit 1; }

FAILURES=0
declare -a RESULTS=()
pass() { ok "$2"; RESULTS+=("$1|PASS|$2"); }
fail() { color_red "    FAIL: $2"; RESULTS+=("$1|FAIL|$2"); FAILURES=$((FAILURES + 1)); }

DAEMON_PID=""
cleanup() {
  [ -n "${DAEMON_PID}" ] && kill "${DAEMON_PID}" 2>/dev/null
  return 0
}
trap cleanup EXIT

# --- prerequisites -----------------------------------------------------------

step "Prerequisites"
[ -x "${BIN}" ] \
  || die "no release binary at ${BIN}, run: cd ${PERF_SENTINEL_REPO_PATH} && cargo build --release -p perf-sentinel"
command -v python3 >/dev/null 2>&1 || die "python3 is required"
python3 -c 'import opentelemetry.proto' 2>/dev/null \
  || die "send_corpus.py needs opentelemetry-proto: pip install -r ${LAB_ROOT}/tools/tracegen/requirements.txt"
VERSION="$("${BIN}" --version 2>/dev/null | awk '{print $2}')"
PRODUCT_COMMIT="$(git -C "${PERF_SENTINEL_REPO_PATH}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
ok "under test: ${BIN} ${VERSION} (${PRODUCT_COMMIT})"

# --- helpers -----------------------------------------------------------------

write_config() {  # $1 = file, $2 = extra [daemon.correlation] lines
  cat > "$1" <<EOF
[daemon]
listen_address = "127.0.0.1"
listen_port_http = ${DAEMON_HTTP_PORT}
listen_port_grpc = ${DAEMON_GRPC_PORT}
api_enabled = true
trace_ttl_ms = 1000

[daemon.ack]
enabled = false

[daemon.correlation]
enabled = true
window_minutes = 10
lag_threshold_ms = 2000
min_co_occurrences = 5
$2

[detection]
n_plus_one_min_occurrences = 5
EOF
}

start_daemon() {  # $1 = config, $2 = log
  curl -fsS "${DAEMON_URL}/api/status" >/dev/null 2>&1 \
    && die "something already serves ${DAEMON_URL}, leftover daemon from a previous run?"
  "${BIN}" watch --config "$1" > "$2" 2>&1 &
  DAEMON_PID=$!
  for _ in $(seq 1 80); do
    curl -fsS "${DAEMON_URL}/api/status" >/dev/null 2>&1 && return 0
    kill -0 "${DAEMON_PID}" 2>/dev/null || return 1
    sleep 0.25
  done
  return 1
}

stop_daemon() {
  kill "${DAEMON_PID}" 2>/dev/null
  wait "${DAEMON_PID}" 2>/dev/null
  DAEMON_PID=""
}

# Five minutes back on a 30 s stratum boundary: the corpus spans four
# minutes, all in the past and inside one 10 min window.
anchor_ms() { python3 -c 'import time; print(int(time.time() * 1000) // 30000 * 30000 - 300000)'; }

send() {  # $1 = corpus
  python3 "${SEND}" --endpoint "${DAEMON_URL}" --corpus "$1" --anchor-ms "$(anchor_ms)" \
    > "${TMP_DIR}/$1-corpus.json" 2> "${TMP_DIR}/$1-send.err" \
    || die "sending the $1 corpus failed: $(tail -2 "${TMP_DIR}/$1-send.err")"
  # One TTL, the analysis tick, and the 1 s snapshot throttle.
  sleep 4
  curl -fsS "${DAEMON_URL}/api/correlations" -o "${TMP_DIR}/$1-correlations.json" \
    || die "GET /api/correlations failed"
}

# $1 = correlations json, $2 = source service, $3 = target service. Prints
# the pair as one JSON object, or null.
pair() {
  python3 - "$1" "$2" "$3" <<'PY'
import json, sys
path, src, dst = sys.argv[1:]
hits = [c for c in json.load(open(path))
        if c["source"]["service"] == src and c["target"]["service"] == dst]
print(json.dumps(hits[0] if hits else None))
PY
}

field() { python3 -c 'import json, sys; p = json.loads(sys.argv[1]); print("nopair" if p is None else p.get(sys.argv[2], "absent"))' "$1" "$2"; }

# --- run 1: the coupled corpus -----------------------------------------------

step "Run 1: a coupled pair and the same coupling with bursts of ${BURST} sources"
write_config "${TMP_DIR}/coupled.toml" ""
start_daemon "${TMP_DIR}/coupled.toml" "${TMP_DIR}/coupled.log" \
  || die "the daemon never became ready: $(tail -3 "${TMP_DIR}/coupled.log")"
send coupled
ok "$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))))" "${TMP_DIR}/coupled-corpus.json") findings sent, $(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))))" "${TMP_DIR}/coupled-correlations.json") pairs published"
AB="$(pair "${TMP_DIR}/coupled-correlations.json" csig-a csig-b)"
CD="$(pair "${TMP_DIR}/coupled-correlations.json" csig-c csig-d)"

step "Q1. The coupled pair is published on its q-value"
Q1="$(python3 - "${AB}" "${SLOTS}" <<'PY'
import json, sys
p, slots = json.loads(sys.argv[1]), int(sys.argv[2])
if p is None:
    print("A -> B not published"); raise SystemExit
need = ("q_value", "p_value", "lift", "expected_co_occurrences", "approximate")
missing = [k for k in need if k not in p]
if missing:
    print("A -> B published without %s" % ", ".join(missing)); raise SystemExit
bad = []
if not p["q_value"] <= 0.05: bad.append("q_value %r" % p["q_value"])
if not p["p_value"] <= p["q_value"]: bad.append("p_value %r above q_value" % p["p_value"])
if not p["lift"] > 1: bad.append("lift %r" % p["lift"])
if p["approximate"] is not False: bad.append("approximate %r" % p["approximate"])
if p["co_occurrence_count"] != slots: bad.append("K %r" % p["co_occurrence_count"])
if abs(p["lift"] - p["co_occurrence_count"] / p["expected_co_occurrences"]) > 1e-9 * p["lift"]:
    bad.append("lift %r is not K / E[K]" % p["lift"])
print("OK K=%d E[K]=%.3f lift=%.2f p=%.3g q=%.3g approximate=false" % (
    p["co_occurrence_count"], p["expected_co_occurrences"], p["lift"], p["p_value"], p["q_value"])
    if not bad else "; ".join(bad))
PY
)"
case "${Q1}" in
  OK*) pass "Q1.coupled" "A -> B ${Q1#OK }" ;;
  *)   fail "Q1.coupled" "${Q1}" ;;
esac

step "Q3. A burst of sources closer than the lag counts once"
CD_K="$(field "${CD}" co_occurrence_count)"
CD_N="$(field "${CD}" source_total_occurrences)"
AB_K="$(field "${AB}" co_occurrence_count)"
C_SENT="$(python3 -c "import json,sys; print(sum(e['service'] == 'csig-c' for e in json.load(open(sys.argv[1]))))" "${TMP_DIR}/coupled-corpus.json")"
if [ "${CD_K}" = "${SLOTS}" ] && [ "${CD_N}" = "${SLOTS}" ] && [ "${AB_K}" = "${SLOTS}" ] \
   && [ "${C_SENT}" = "$((SLOTS * BURST))" ]; then
  pass "Q3.burst" "C -> D K=${CD_K} over ${CD_N} sources from ${C_SENT} C findings, A -> B K=${AB_K}"
else
  fail "Q3.burst" "C -> D K=${CD_K} sources=${CD_N} from ${C_SENT} C findings, A -> B K=${AB_K}; expected ${SLOTS}, ${SLOTS}, $((SLOTS * BURST)), ${SLOTS}"
fi

step "Q4. /api/config shows the default FDR settings"
curl -fsS "${DAEMON_URL}/api/config" -o "${TMP_DIR}/coupled-config.json" || echo '{}' > "${TMP_DIR}/coupled-config.json"
read -r ALPHA METHOD < <(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print(c.get("correlation_fdr_alpha","absent"), c.get("correlation_fdr_method","absent"))' "${TMP_DIR}/coupled-config.json")
if [ "${ALPHA}" = "0.05" ] && [ "${METHOD}" = "bh" ]; then
  pass "Q4.default" "correlation_fdr_alpha ${ALPHA}, correlation_fdr_method ${METHOD}"
else
  fail "Q4.default" "correlation_fdr_alpha ${ALPHA}, correlation_fdr_method ${METHOD}; expected 0.05 and bh"
fi
stop_daemon

# --- run 2: the shared spike -------------------------------------------------

step "Run 2: independent streams sharing a traffic peak"
write_config "${TMP_DIR}/spike.toml" "# The 0.52 default, written so 0.51 drops its 0.7 floor too and only the
# q-value gate tells the builds apart.
min_confidence = 0.0"
start_daemon "${TMP_DIR}/spike.toml" "${TMP_DIR}/spike.log" \
  || die "the daemon never became ready: $(tail -3 "${TMP_DIR}/spike.log")"
send spike
EF="$(pair "${TMP_DIR}/spike-correlations.json" csig-e csig-f)"
FE="$(pair "${TMP_DIR}/spike-correlations.json" csig-f csig-e)"

step "Q2. The shared peak is not published"
if [ "${EF}" = "null" ] && [ "${FE}" = "null" ]; then
  pass "Q2.spike" "neither E -> F nor F -> E is published ($(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))))" "${TMP_DIR}/spike-corpus.json") findings, 75% of each stream inside the same 60 s)"
else
  fail "Q2.spike" "published: E -> F $(field "${EF}" co_occurrence_count) co-occurrences q=$(field "${EF}" q_value), F -> E $(field "${FE}" co_occurrence_count) q=$(field "${FE}" q_value)"
fi
stop_daemon

# --- run 3: trace ids against event time -------------------------------------

step "Run 3: the same bursts and a steady flow, trace ids in reverse event time"
write_config "${TMP_DIR}/unordered.toml" ""
start_daemon "${TMP_DIR}/unordered.toml" "${TMP_DIR}/unordered.log" \
  || die "the daemon never became ready: $(tail -3 "${TMP_DIR}/unordered.log")"
send unordered
AB="$(pair "${TMP_DIR}/unordered-correlations.json" csig-a csig-b)"
CD="$(pair "${TMP_DIR}/unordered-correlations.json" csig-c csig-d)"
GH="$(pair "${TMP_DIR}/unordered-correlations.json" csig-g csig-h)"

step "Q6. Sources stay a lag apart when trace ids do not follow time"
CD_K="$(field "${CD}" co_occurrence_count)"
CD_N="$(field "${CD}" source_total_occurrences)"
AB_K="$(field "${AB}" co_occurrence_count)"
if [ "${CD_K}" = "${SLOTS}" ] && [ "${CD_N}" = "${SLOTS}" ] && [ "${AB_K}" = "${SLOTS}" ]; then
  pass "Q6.burst" "C -> D K=${CD_K} over ${CD_N} sources, A -> B K=${AB_K}"
else
  fail "Q6.burst" "C -> D K=${CD_K} sources=${CD_N}, A -> B K=${AB_K}; expected ${SLOTS} each"
fi
# 8 flows spanning 11 s at a 2 s lag: 6 sources each, 48 out of 96 findings.
GH_K="$(field "${GH}" co_occurrence_count)"
GH_N="$(field "${GH}" source_total_occurrences)"
G_SENT="$(python3 -c "import json,sys; print(sum(e['service'] == 'csig-g' for e in json.load(open(sys.argv[1]))))" "${TMP_DIR}/unordered-corpus.json")"
if [ "${GH_K}" = "48" ] && [ "${GH_N}" = "48" ] && [ "${G_SENT}" = "96" ]; then
  pass "Q6.steady" "G -> H K=${GH_K} over ${GH_N} sources from ${G_SENT} G findings"
else
  fail "Q6.steady" "G -> H K=${GH_K} sources=${GH_N} from ${G_SENT} G findings; expected 48, 48, 96"
fi
stop_daemon

# --- run 4: settings and warnings --------------------------------------------

step "Q5. Deprecated and out-of-range settings are warned about"
cat > "${TMP_DIR}/warn.toml" <<EOF
[daemon]
listen_address = "127.0.0.1"
listen_port_http = ${DAEMON_HTTP_PORT}
listen_port_grpc = ${DAEMON_GRPC_PORT}
api_enabled = true

[daemon.ack]
enabled = false

[daemon.correlation]
enabled = true
window_minutes = 90
lag_threshold_ms = 20000
min_confidence = 0.5
fdr_alpha = 0.1
fdr_method = "by"
EOF
if start_daemon "${TMP_DIR}/warn.toml" "${TMP_DIR}/warn.log"; then
  STARTED=yes
else
  STARTED=no
fi
LOG="$(sed -e $'s/\x1b\\[[0-9;]*m//g' "${TMP_DIR}/warn.log")"
if [ "${STARTED}" = "yes" ] && printf '%s' "${LOG}" | grep -q "min_confidence is deprecated"; then
  pass "Q5.deprecated" "$(printf '%s\n' "${LOG}" | grep -m1 -o "min_confidence is deprecated[^;]*")"
else
  fail "Q5.deprecated" "started=${STARTED}, no deprecation warning: $(printf '%s\n' "${LOG}" | tail -2 | tr '\n' ' ')"
fi
if printf '%s' "${LOG}" | grep -q "correlation.lag_threshold_ms above" \
   && printf '%s' "${LOG}" | grep -q "correlation.window_minutes = 90 is above"; then
  pass "Q5.ranges" "lag 20000 ms and window 90 min both warned"
else
  fail "Q5.ranges" "missing the lag or window warning: $(printf '%s\n' "${LOG}" | grep -i warn | tr '\n' ' ' | head -c 300)"
fi
if [ "${STARTED}" = "yes" ]; then
  curl -fsS "${DAEMON_URL}/api/config" -o "${TMP_DIR}/warn-config.json" || echo '{}' > "${TMP_DIR}/warn-config.json"
else
  echo '{}' > "${TMP_DIR}/warn-config.json"
fi
read -r ALPHA METHOD < <(python3 -c 'import json,sys; c=json.load(open(sys.argv[1])); print(c.get("correlation_fdr_alpha","absent"), c.get("correlation_fdr_method","absent"))' "${TMP_DIR}/warn-config.json")
if [ "${ALPHA}" = "0.1" ] && [ "${METHOD}" = "by" ]; then
  pass "Q4.set" "correlation_fdr_alpha ${ALPHA}, correlation_fdr_method ${METHOD} as the TOML sets them"
else
  fail "Q4.set" "correlation_fdr_alpha ${ALPHA}, correlation_fdr_method ${METHOD}; expected 0.1 and by"
fi
[ "${STARTED}" = "yes" ] && stop_daemon
DAEMON_PID=""

# --- verdict -----------------------------------------------------------------

VERDICT=PASS
[ "${FAILURES}" -eq 0 ] || VERDICT=FAIL
{
  echo "# ${SCENARIO}"
  echo
  echo "- Under test: ${BIN} ${VERSION} (${PRODUCT_COMMIT})"
  echo
  echo "| Leg | Result | Detail |"
  echo "| --- | --- | --- |"
  for r in "${RESULTS[@]}"; do
    IFS='|' read -r leg res detail <<< "${r}"
    echo "| ${leg} | ${res} | ${detail} |"
  done
  echo
  echo "Verdict: ${VERDICT}"
} > "${REPORT}"
cat "${REPORT}"
[ "${VERDICT}" = "PASS" ] && color_green "${SCENARIO}: PASS" || { color_red "${SCENARIO}: FAIL"; exit 1; }
