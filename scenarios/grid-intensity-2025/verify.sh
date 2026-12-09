#!/usr/bin/env bash
# Grid intensities refreshed from Ember's 2025 release (perf-sentinel 0.52.1).
#
# 0.52.1 moves Belgium (be, europe-west1) from 109.3 to 151.3 gCO2e/kWh and
# Australia (au, ap-southeast-2) from 524.6 to 518.0, and renormalizes both
# hourly profiles to their annual row. This runs `analyze` over a trace stamped
# 14:32 UTC with each region as [green] default_region, hourly profiles on and
# off, and reads green_summary.regions[0].
#
# Local binary, no cluster. PERF_SENTINEL_CONTROL_BIN, when set, runs the same
# legs on an older binary and expects them to fail (control).

set -euo pipefail

SCENARIO="grid-intensity-2025"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
rm -f "${REPORT}"
SCENARIO_DIR="$(cd "$(dirname "$0")" && pwd)"
TRACES="${SCENARIO_DIR}/fixtures/traces-1432utc.json"
PERF_SENTINEL_REPO_PATH="${PERF_SENTINEL_REPO_PATH:-${HOME}/RustroverProjects/perf-sentinel}"
BIN="${PERF_SENTINEL_LOCAL_BIN:-${PERF_SENTINEL_REPO_PATH}/target/release/perf-sentinel}"
TMP_DIR="$(mktemp -d)"
trap 'rm -rf "${TMP_DIR}"' EXIT

# id region hourly expected_intensity expected_source
LEGS=(
  "G1 be false 151.3 annual"
  "G2 europe-west1 false 151.3 annual"
  "G3 europe-west1 true 146.0 hourly"
  "G4 au false 518.0 annual"
  "G5 ap-southeast-2 true 538.7 hourly"
)

# Prints "PASS" or "FAIL <got>" for one leg on one binary.
run_leg() {
  local bin="$1" region="$2" hourly="$3" want="$4" source="$5" got
  printf '[green]\nenabled = true\ndefault_region = "%s"\nuse_hourly_profiles = %s\n' \
    "${region}" "${hourly}" > "${TMP_DIR}/c.toml"
  got=$("${bin}" analyze --input "${TRACES}" --config "${TMP_DIR}/c.toml" --format json 2>/dev/null \
    | jq -r '.green_summary.regions[0] | "\(.grid_intensity_gco2_kwh) \(.intensity_source)"')
  if awk -v g="${got% *}" -v w="${want}" 'BEGIN { exit !((g - w) ^ 2 < 0.01) }' \
     && [ "${got#* }" = "${source}" ]; then echo PASS; else echo "FAIL ${got}"; fi
}

[ -x "${BIN}" ] || { echo "binary not found: ${BIN}" >&2; exit 1; }
version=$("${BIN}" --version)
{
  echo "# Scenario ${SCENARIO}"
  echo
  echo "Binary: ${version}"
  echo
  echo "| id | region | hourly | expected | result |"
  echo "|----|--------|--------|----------|--------|"
} > "${REPORT}"

failed=0
for leg in "${LEGS[@]}"; do
  read -r id region hourly want source <<< "${leg}"
  result=$(run_leg "${BIN}" "${region}" "${hourly}" "${want}" "${source}")
  [ "${result}" = PASS ] || failed=1
  echo "| ${id} | ${region} | ${hourly} | ${want} ${source} | ${result} |" >> "${REPORT}"
done

if [ -n "${PERF_SENTINEL_CONTROL_BIN:-}" ]; then
  echo >> "${REPORT}"
  echo "Control: $("${PERF_SENTINEL_CONTROL_BIN}" --version), every leg must fail." >> "${REPORT}"
  for leg in "${LEGS[@]}"; do
    read -r id region hourly want source <<< "${leg}"
    result=$(run_leg "${PERF_SENTINEL_CONTROL_BIN}" "${region}" "${hourly}" "${want}" "${source}")
    echo "- ${id}: ${result}" >> "${REPORT}"
    [ "${result}" = PASS ] && failed=1
  done
fi

echo >> "${REPORT}"
if [ "${failed}" = 0 ]; then echo "Verdict: **PASS**" >> "${REPORT}"; else echo "Verdict: **FAIL**" >> "${REPORT}"; fi
cat "${REPORT}"
[ "${failed}" = 0 ]
