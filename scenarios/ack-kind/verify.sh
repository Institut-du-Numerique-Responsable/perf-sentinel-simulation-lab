#!/usr/bin/env bash
# ack-kind: the 0.52.0 acknowledgment kind, from the CLI and the API to the
# daemon JSONL, the CI TOML baseline and the listings.
#
# An ack gets an optional `kind`: `false_positive`, `intentional` or `other`,
# with the CLI spelling `false-positive` accepted. The daemon stores it in its
# JSONL, `GET /api/acks` returns it, `ack list` shows it in a KIND column, and
# `include_toml=true` carries the kind of the CI baseline entries too.
#
#   K1  `ack create --kind false-positive` reaches the daemon: the API lists
#       it as `false_positive`, `ack list` shows it under KIND, the JSONL holds
#       it, and it survives a restart.
#   K2  an unknown kind is refused twice: clap exits 2 and names the accepted
#       values, a raw POST answers 422 and names them, and nothing is stored.
#   K3  a JSONL line written before kinds existed still loads, untyped, and
#       compaction does not invent a `kind` key for it.
#   K4  `/api/acks?include_toml=true` shows the kind of both sources: daemon
#       rows and TOML rows, the TOML alias `false-positive` included, and no
#       `kind` key where none was written.
#
# Self-contained: local release binary, python3, curl. No cluster, no Docker.
# Point PERF_SENTINEL_LOCAL_BIN at an older build for a control run.
set -uo pipefail

SCENARIO="ack-kind"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
PERF_SENTINEL_REPO_PATH="${PERF_SENTINEL_REPO_PATH:-${HOME}/RustroverProjects/perf-sentinel}"
PERF_SENTINEL_LOCAL_BIN="${PERF_SENTINEL_LOCAL_BIN:-${PERF_SENTINEL_REPO_PATH}/target/release/perf-sentinel}"
BIN="${PERF_SENTINEL_LOCAL_BIN}"

DAEMON_HTTP_PORT="${ACK_KIND_HTTP_PORT:-14871}"
DAEMON_GRPC_PORT="${ACK_KIND_GRPC_PORT:-14872}"
DAEMON_URL="http://127.0.0.1:${DAEMON_HTTP_PORT}"

# The store validates the signature format, never that a finding exists.
SIG_FP="n_plus_one_sql:kind-svc:GET__api_orders:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"
SIG_BAD="slow_sql:kind-svc:GET__api_reports:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"
SIG_RAW="redundant_sql:kind-svc:GET__api_carts:cccccccccccccccccccccccccccccccc"
SIG_OLD="n_plus_one_sql:legacy-svc:GET__api_users:dddddddddddddddddddddddddddddddd"
SIG_T_INT="slow_sql:baseline-svc:GET__api_invoices:eeeeeeeeeeeeeeeeeeeeeeeeeeeeeeee"
SIG_T_FP="n_plus_one_sql:baseline-svc:GET__api_items:ffffffffffffffffffffffffffffffff"
SIG_T_NONE="redundant_sql:baseline-svc:GET__api_tags:00000000000000000000000000000000"
export SIG_FP SIG_BAD SIG_RAW SIG_OLD SIG_T_INT SIG_T_FP SIG_T_NONE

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
VERSION="$("${BIN}" --version 2>/dev/null | awk '{print $2}')"
PRODUCT_COMMIT="$(git -C "${PERF_SENTINEL_REPO_PATH}" rev-parse --short HEAD 2>/dev/null || echo unknown)"
ok "under test: ${BIN} ${VERSION} (${PRODUCT_COMMIT})"

# --- fixtures ----------------------------------------------------------------

cat > "${TMP_DIR}/daemon.toml" <<EOF
[daemon]
listen_address = "127.0.0.1"
listen_port_http = ${DAEMON_HTTP_PORT}
listen_port_grpc = ${DAEMON_GRPC_PORT}
api_enabled = true

[daemon.ack]
enabled = true
storage_path = "${TMP_DIR}/acks.jsonl"
toml_path = "${TMP_DIR}/acknowledgments.toml"

[daemon.correlation]
enabled = false
EOF

# Three baseline entries: one per spelling of a kind, and one without.
cat > "${TMP_DIR}/acknowledgments.toml" <<EOF
[[acknowledged]]
signature = "${SIG_T_INT}"
acknowledged_by = "ci-bot@lab"
acknowledged_at = "2026-12-01"
reason = "aggregation kept on purpose"
kind = "intentional"

[[acknowledged]]
signature = "${SIG_T_FP}"
acknowledged_by = "ci-bot@lab"
acknowledged_at = "2026-12-01"
reason = "the batch is already a single IN query"
kind = "false-positive"

[[acknowledged]]
signature = "${SIG_T_NONE}"
acknowledged_by = "ci-bot@lab"
acknowledged_at = "2026-12-01"
reason = "written before kinds existed"
EOF

# A line as 0.51 wrote it: no kind key at all.
printf '{"action":"ack","signature":"%s","by":"sre@lab","reason":"written by 0.51","at":"2026-12-01T10:00:00Z"}\n' \
  "${SIG_OLD}" > "${TMP_DIR}/acks.jsonl"

start_daemon() {
  curl -fsS "${DAEMON_URL}/api/status" >/dev/null 2>&1 \
    && die "something already serves ${DAEMON_URL}, leftover daemon from a previous run?"
  "${BIN}" watch --config "${TMP_DIR}/daemon.toml" >> "${TMP_DIR}/daemon.log" 2>&1 &
  DAEMON_PID=$!
  for _ in $(seq 1 80); do
    curl -fsS "${DAEMON_URL}/api/status" >/dev/null 2>&1 && return 0
    kill -0 "${DAEMON_PID}" 2>/dev/null || break
    sleep 0.25
  done
  die "the daemon never became ready: $(tail -3 "${TMP_DIR}/daemon.log")"
}

stop_daemon() {
  kill "${DAEMON_PID}" 2>/dev/null
  wait "${DAEMON_PID}" 2>/dev/null
  DAEMON_PID=""
}

# $1 = listing json, $2 = signature: prints the row's kind, "nokey" when the
# row has no kind key, "norow" when the signature is not listed.
kind_of() {
  python3 - "$1" "$2" <<'PY'
import json, sys
rows = [r for r in json.load(open(sys.argv[1])) if r.get("signature") == sys.argv[2]]
print("norow" if not rows else rows[0].get("kind", "nokey"))
PY
}

strip_ansi() { sed -e $'s/\x1b\\[[0-9;]*m//g'; }

step "Start the daemon on a pre-0.52 JSONL and a typed TOML baseline"
start_daemon
ok "daemon ready on ${DAEMON_URL}"

# --- K1 ----------------------------------------------------------------------

step "K1. ack create --kind false-positive reaches the daemon"
"${BIN}" ack --daemon "${DAEMON_URL}" create --signature "${SIG_FP}" \
  --reason "the detector misreads the batched call" --kind false-positive --by sre@lab \
  > "${TMP_DIR}/k1-create.out" 2> "${TMP_DIR}/k1-create.err"
K1_RC=$?
curl -fsS "${DAEMON_URL}/api/acks" -o "${TMP_DIR}/k1-acks.json" || echo '[]' > "${TMP_DIR}/k1-acks.json"
K1_KIND="$(kind_of "${TMP_DIR}/k1-acks.json" "${SIG_FP}")"
if [ "${K1_RC}" -eq 0 ] && [ "${K1_KIND}" = "false_positive" ]; then
  pass "K1.api" "exit 0, /api/acks lists kind ${K1_KIND}"
else
  fail "K1.api" "exit ${K1_RC} ($(head -c 200 "${TMP_DIR}/k1-create.err")), /api/acks kind ${K1_KIND}, expected false_positive"
fi

"${BIN}" ack --daemon "${DAEMON_URL}" list 2>&1 | strip_ansi > "${TMP_DIR}/k1-list.txt"
K1_LIST="$(python3 - "${TMP_DIR}/k1-list.txt" <<'PY'
import os, sys
lines = open(sys.argv[1]).read().splitlines()
head = next((l for l in lines if l.startswith("SIGNATURE")), None)
if head is None or "KIND" not in head.split():
    print("no KIND column: %r" % (lines[:2],)); raise SystemExit
col = head.split().index("KIND")
cells = {l.split()[0]: l.split()[col] for l in lines if l.split() and l.split()[0] in
         (os.environ["SIG_FP"], os.environ["SIG_OLD"])}
print("OK %s %s" % (cells.get(os.environ["SIG_FP"]), cells.get(os.environ["SIG_OLD"])))
PY
)"
if [ "${K1_LIST}" = "OK false_positive -" ]; then
  pass "K1.list" "ack list KIND column: false_positive for the new ack, - for the 0.51 line"
else
  fail "K1.list" "ack list: ${K1_LIST}, expected KIND false_positive and -"
fi

if grep -F "${SIG_FP}" "${TMP_DIR}/acks.jsonl" | grep -q '"kind":"false_positive"'; then
  pass "K1.jsonl" "the JSONL line carries \"kind\":\"false_positive\""
else
  fail "K1.jsonl" "the JSONL holds no kind for ${SIG_FP}: $(grep -F "${SIG_FP}" "${TMP_DIR}/acks.jsonl")"
fi

# --- K2 ----------------------------------------------------------------------

step "K2. an unknown kind is refused by clap and by the API"
"${BIN}" ack --daemon "${DAEMON_URL}" create --signature "${SIG_BAD}" \
  --reason "typo" --kind bogus > "${TMP_DIR}/k2-cli.out" 2> "${TMP_DIR}/k2-cli.err"
K2_RC=$?
# Exit 2 alone would also come from a build that has no --kind at all: the
# message has to name the value and the accepted ones.
if [ "${K2_RC}" -eq 2 ] && grep -q "bogus" "${TMP_DIR}/k2-cli.err" \
   && grep -q "false-positive" "${TMP_DIR}/k2-cli.err" \
   && grep -q "intentional" "${TMP_DIR}/k2-cli.err" && grep -q "other" "${TMP_DIR}/k2-cli.err"; then
  pass "K2.cli" "exit 2, $(grep -m1 -i "invalid" "${TMP_DIR}/k2-cli.err" | strip_ansi)"
else
  fail "K2.cli" "exit ${K2_RC}: $(strip_ansi < "${TMP_DIR}/k2-cli.err" | head -2 | tr '\n' ' ')"
fi

RAW_ENC="$(python3 -c "import urllib.parse, os; print(urllib.parse.quote(os.environ['SIG_RAW'], safe=''))")"
K2_CODE="$(curl -s -o "${TMP_DIR}/k2-post.body" -w '%{http_code}' -X POST \
  -H "Content-Type: application/json" -d '{"by":"sre@lab","reason":"typo","kind":"wontfix"}' \
  "${DAEMON_URL}/api/findings/${RAW_ENC}/ack")"
if [ "${K2_CODE}" = "422" ] && grep -q "wontfix" "${TMP_DIR}/k2-post.body" \
   && grep -q "false_positive" "${TMP_DIR}/k2-post.body"; then
  pass "K2.api" "raw POST answered 422: $(head -c 160 "${TMP_DIR}/k2-post.body")"
else
  fail "K2.api" "raw POST answered ${K2_CODE}: $(head -c 200 "${TMP_DIR}/k2-post.body")"
fi

curl -fsS "${DAEMON_URL}/api/acks" -o "${TMP_DIR}/k2-acks.json" || echo '[]' > "${TMP_DIR}/k2-acks.json"
if [ "$(kind_of "${TMP_DIR}/k2-acks.json" "${SIG_BAD}")" = "norow" ] \
   && [ "$(kind_of "${TMP_DIR}/k2-acks.json" "${SIG_RAW}")" = "norow" ] \
   && ! grep -qF -e "${SIG_BAD}" -e "${SIG_RAW}" "${TMP_DIR}/acks.jsonl"; then
  pass "K2.stored" "neither refused ack is listed nor written to the JSONL"
else
  fail "K2.stored" "a refused ack was stored"
fi

# --- K3 ----------------------------------------------------------------------

step "K3. a JSONL line without kind still loads, before and after a restart"
K3_BEFORE="$(kind_of "${TMP_DIR}/k1-acks.json" "${SIG_OLD}")"
stop_daemon
start_daemon
curl -fsS "${DAEMON_URL}/api/acks" -o "${TMP_DIR}/k3-acks.json" || echo '[]' > "${TMP_DIR}/k3-acks.json"
K3_AFTER="$(kind_of "${TMP_DIR}/k3-acks.json" "${SIG_OLD}")"
K3_FP="$(kind_of "${TMP_DIR}/k3-acks.json" "${SIG_FP}")"
OLD_LINE="$(grep -F "${SIG_OLD}" "${TMP_DIR}/acks.jsonl")"
if [ "${K3_BEFORE}" = "nokey" ] && [ "${K3_AFTER}" = "nokey" ] \
   && [ -n "${OLD_LINE}" ] && ! printf '%s' "${OLD_LINE}" | grep -q '"kind"'; then
  pass "K3.legacy" "the 0.51 line is listed untyped before and after the restart, and compaction kept it without a kind key"
else
  fail "K3.legacy" "0.51 line: before ${K3_BEFORE}, after ${K3_AFTER}, on disk ${OLD_LINE:-absent}"
fi
if [ "${K3_FP}" = "false_positive" ]; then
  pass "K3.restart" "the typed ack keeps its kind across the restart"
else
  fail "K3.restart" "after the restart the typed ack reads ${K3_FP}"
fi

# --- K4 ----------------------------------------------------------------------

step "K4. include_toml=true shows the kind of daemon and TOML rows"
curl -fsS "${DAEMON_URL}/api/acks?include_toml=true" -o "${TMP_DIR}/k4-acks.json" \
  || echo '[]' > "${TMP_DIR}/k4-acks.json"
K4="$(python3 - "${TMP_DIR}/k4-acks.json" <<'PY'
import json, os, sys
rows = {r["signature"]: r for r in json.load(open(sys.argv[1]))}
want = {
    "SIG_FP": ("daemon", "false_positive"),
    "SIG_OLD": ("daemon", None),
    "SIG_T_INT": ("toml", "intentional"),
    "SIG_T_FP": ("toml", "false_positive"),
    "SIG_T_NONE": ("toml", None),
}
bad = []
for var, (source, kind) in want.items():
    r = rows.get(os.environ[var])
    if r is None:
        bad.append("%s missing" % var)
        continue
    if r.get("source") != source:
        bad.append("%s source %r" % (var, r.get("source")))
    if kind is None and "kind" in r:
        bad.append("%s has kind %r, expected no key" % (var, r["kind"]))
    if kind is not None and r.get("kind") != kind:
        bad.append("%s kind %r, expected %r" % (var, r.get("kind"), kind))
print("OK" if not bad else "; ".join(bad))
PY
)"
if [ "${K4}" = "OK" ]; then
  pass "K4.include_toml" "daemon false_positive and untyped, toml intentional, false-positive read as false_positive, and untyped"
else
  fail "K4.include_toml" "${K4}"
fi

stop_daemon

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
