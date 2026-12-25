#!/usr/bin/env bash
# Batch analysis on several threads (0.56.0).
#
# Since 0.56.0 the batch commands normalize events and run the per-trace
# detectors on one thread per core. The report must not depend on the thread
# count, and a run under --memory-limit-mib must default to one thread: every
# thread counts against the cap, and one per core does not fit a low one.
#
#   T1  JSON and SARIF are the same on 1 thread, 8 threads and the default
#   T2  they are the ones the control release (0.55.0, single-threaded) prints
#   T3  under the cap, the default thread count completes with the same report
#   T4  under the cap, RAYON_NUM_THREADS=0 behaves as unset
#   T5  under the cap, 32 threads abort: the cap bites. T3 and T4 only catch a
#       lost default on a host with 12 cores or more, the report prints the count
#
# Needs Docker only, no cluster.
#
# Optional knobs:
#   PERF_SENTINEL_IMAGE / PERF_SENTINEL_VERSION   image under test (resolve-image.sh)
#   CONTROL_IMAGE                                 default the published 0.55.0
#   CAP_MIB                                       default 200: one thread fits these
#                                                 events, 12 or more do not

set -euo pipefail

SCENARIO="batch-analysis-threads"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
SCENARIO_DIR="$(cd "$(dirname "$0")" && pwd)"
LAB_ROOT="$(cd "${SCENARIO_DIR}/../.." && pwd)"
CAP_MIB="${CAP_MIB:-200}"
# Frozen on purpose: the last release that analyzed on one thread.
CONTROL_IMAGE="${CONTROL_IMAGE:-ghcr.io/institut-du-numerique-responsable/perf-sentinel:0.55.0}"
# shellcheck source=../../scripts/resolve-image.sh
. "${LAB_ROOT}/scripts/resolve-image.sh"

rm -rf "${TMP_DIR}"
mkdir -p "${TMP_DIR}"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
warn() { color_red   "    warn: $*"; }
die()  { color_red   "    error: $*"; cat "${REPORT}" 2>/dev/null || true; exit 1; }

ROWS=""
FAILED=0
record() { # id, 0 when it passed, detail
  if [ "$2" -eq 0 ]; then
    ok "$1 $3"; ROWS="${ROWS}| $1 | PASS | $3 |"$'\n'
  else
    warn "$1 $3"; ROWS="${ROWS}| $1 | FAIL | $3 |"$'\n'; FAILED=1
  fi
}

# analyze <image> <threads, "-" for unset> <cap in MiB, "-" for none> <format> <out>
# Returns the exit code. The report's wall-clock and version fields are masked.
analyze() {
  local env=() cap=() code=0
  [ "$2" = "-" ] || env=(-e "RAYON_NUM_THREADS=$2")
  [ "$3" = "-" ] || cap=(--memory-limit-mib "$3")
  docker run --rm ${env[@]+"${env[@]}"} -v "${TMP_DIR}:/w:ro" "$1" ${cap[@]+"${cap[@]}"} \
    analyze --input /w/events.json --format "$4" > "$5.raw" 2> "$5.log" || code=$?
  sed -E -e 's/"duration_ms": [0-9]+/"duration_ms": 0/' \
         -e 's/"(binary_version|version|semanticVersion)": "0\.[0-9]+\.[0-9]+"/"\1": "X"/' "$5.raw" > "$5"
  return "${code}"
}

step "1. Synthetic events: 400 traces, every fifth one with an N+1 and duplicates"
python3 - "${TMP_DIR}/events.json" <<'PY'
import json, sys
events = []
for t in range(400):
    for s in range(60):
        ms = t * 7 + s * 11
        loop = t % 5 == 0 and s < 30
        events.append({
            "timestamp": f"2026-12-21T10:{ms // 60000:02d}:{ms // 1000 % 60:02d}.{ms % 1000:03d}Z",
            "trace_id": f"trace-{t:05d}", "span_id": f"span-{t}-{s}",
            "service": f"svc-{t % 7}", "type": "sql", "operation": "SELECT",
            "target": f"SELECT * FROM item WHERE order_id = {s // 2}" if loop
                      else f"SELECT c{s} FROM t{s % 13} WHERE id = {t}",
            "duration_us": 800 + s,
            "source": {"endpoint": f"GET /api/orders/{t % 11}", "method": "OrderService::load"},
        })
json.dump(events, open(sys.argv[1], "w"))
PY
ok "$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))), 'events')" "${TMP_DIR}/events.json")"

step "2. Same report whatever the thread count (${IMAGE})"
CPUS=$(docker info --format '{{.NCPU}}')
for format in json sarif; do
  for threads in 1 8 -; do
    analyze "${IMAGE}" "${threads}" - "${format}" "${TMP_DIR}/t${threads}.${format}" \
      || die "analyze failed on ${threads} threads, see ${TMP_DIR}/t${threads}.${format}.log"
  done
done
FINDINGS=$(python3 -c "import json,sys; print(len(json.load(open(sys.argv[1]))['findings']))" "${TMP_DIR}/t1.json")
rc=0
[ "${FINDINGS}" -gt 0 ] || rc=1
for format in json sarif; do
  cmp -s "${TMP_DIR}/t1.${format}" "${TMP_DIR}/t8.${format}" || rc=1
  cmp -s "${TMP_DIR}/t1.${format}" "${TMP_DIR}/t-.${format}" || rc=1
done
record T1 "${rc}" "${FINDINGS} findings, JSON and SARIF on 1, 8 and default threads (${CPUS} CPUs)"

step "3. Same report as the control release (${CONTROL_IMAGE})"
rc=0
for format in json sarif; do
  analyze "${CONTROL_IMAGE}" - - "${format}" "${TMP_DIR}/control.${format}" || die "control analyze failed"
  # 0.58.0 widened the carbon bounds (ghg_lognormal_bounds_v3): they are left out of the
  # comparison, the central figures and the findings are not.
  if [ "${format}" = json ]; then
    for side in control t1; do
      jq 'walk(if type == "object" then del(.uncertainty_model, .low, .high) else . end)' \
        "${TMP_DIR}/${side}.json" > "${TMP_DIR}/${side}.nobounds" || rc=1
    done
    cmp -s "${TMP_DIR}/control.nobounds" "${TMP_DIR}/t1.nobounds" || rc=1
  else
    cmp -s "${TMP_DIR}/control.${format}" "${TMP_DIR}/t1.${format}" || rc=1
  fi
done
record T2 "${rc}" "JSON and SARIF against the control, version, duration and carbon bounds masked"

step "4. Under --memory-limit-mib ${CAP_MIB}"
for leg in "T3 -" "T4 0"; do
  read -r id threads <<< "${leg}"
  code=0
  analyze "${IMAGE}" "${threads}" "${CAP_MIB}" json "${TMP_DIR}/cap${threads}.json" || code=$?
  rc=0
  { [ "${code}" -eq 0 ] && cmp -s "${TMP_DIR}/cap${threads}.json" "${TMP_DIR}/t1.json"; } || rc=1
  record "${id}" "${rc}" "exit ${code}, RAYON_NUM_THREADS ${threads/-/unset}, cap ${CAP_MIB} MiB on ${CPUS} CPUs"
done
code=0
analyze "${IMAGE}" 32 "${CAP_MIB}" json "${TMP_DIR}/cap32.json" || code=$?
rc=0
{ [ "${code}" -ne 0 ] && grep -qE "ThreadPoolBuildError|memory allocation" "${TMP_DIR}/cap32.json.log"; } || rc=1
record T5 "${rc}" "exit ${code} on 32 threads under the cap"

{
  echo "# ${SCENARIO}"
  echo
  echo "Date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Image: ${IMAGE}"
  echo "Control: ${CONTROL_IMAGE}"
  echo
  echo "| id | verdict | detail |"
  echo "|----|---------|--------|"
  printf '%s' "${ROWS}"
  echo
  [ "${FAILED}" -eq 0 ] && echo "**Verdict: PASS**" || echo "**Verdict: FAIL**"
} > "${REPORT}"

[ "${FAILED}" -eq 0 ] || die "FAIL, see ${REPORT}"
ok "PASS, see ${REPORT}"
