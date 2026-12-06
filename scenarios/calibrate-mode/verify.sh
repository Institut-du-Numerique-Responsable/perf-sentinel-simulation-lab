#!/usr/bin/env bash
# calibrate mode: energy coefficients calibration.
#
# Note: `calibrate` is NOT for anti-pattern thresholds (the brief was
# wrong on that). It is for energy coefficients (cf. `calibrate --help`:
# "Calibrate energy coefficients from real measurements").

set -euo pipefail

SCENARIO="calibrate-mode"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
# The image under validation, resolved by scripts/resolve-image.sh:
# PERF_SENTINEL_IMAGE, then PERF_SENTINEL_VERSION, then the daemon manifest pin.
# It used to be hardcoded to 0.5.21, so the gate reported a PASS for a version
# this scenario had never executed.
LAB_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
# shellcheck source=../../scripts/resolve-image.sh
. "${LAB_ROOT}/scripts/resolve-image.sh"
TRACES_FIXTURE="${LAB_ROOT}/artifacts/fixtures/em-real-time-traces.json"
mkdir -p "${TMP_DIR}"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
die()  { color_red   "    error: $*"; cat "${REPORT}" 2>/dev/null || true; exit 1; }

verdict="UNKNOWN"

step "Verify trace fixture is present"
if [ ! -s "${TRACES_FIXTURE}" ]; then
  die "missing trace fixture ${TRACES_FIXTURE}, run scripts/capture-trace-fixture.sh first"
fi
ok "trace fixture present ($(wc -c < "${TRACES_FIXTURE}") bytes)"

step "Generate synthetic power_watts CSV that overlaps the trace window"
# Format expected by `calibrate --measured-energy` (discovered via probe):
# `timestamp,service,power_watts` with ISO-8601 UTC timestamps. The CSV
# must overlap the trace start times, otherwise calibrate skips with
# "no I/O ops found for service in the observation window".
python3 > "${TMP_DIR}/power.csv" << EOF
import json
from datetime import datetime, timezone, timedelta

with open('${TRACES_FIXTURE}') as f:
    data = json.load(f)
starts = [s.get('startTime', 0) for trace in data.get('data', []) for s in trace.get('spans', [])]
if not starts:
    raise SystemExit("no spans in fixture")
min_us, max_us = min(starts), max(starts)
window_seconds = max(60, (max_us - min_us) // 1_000_000 + 1)
start_dt = datetime.fromtimestamp(min_us / 1_000_000, tz=timezone.utc)
print("timestamp,service,power_watts")
services_with_load = [
    ("order-service", 18.0),
    ("payment-service", 14.0),
    ("notification-service", 11.0),
]
for offset in range(0, window_seconds, 30):
    ts = (start_dt + timedelta(seconds=offset)).strftime('%Y-%m-%dT%H:%M:%SZ')
    for svc, watts in services_with_load:
        print(f"{ts},{svc},{watts}")
EOF
ok "synthetic CSV: $(wc -l < "${TMP_DIR}/power.csv") lines covering trace window"

step "Run perf-sentinel calibrate"
if docker run --rm -u "$(id -u):$(id -g)" \
     -v "${TRACES_FIXTURE}:/input/traces.json:ro" \
     -v "${TMP_DIR}/power.csv:/input/power.csv:ro" \
     -v "${TMP_DIR}:/output" \
     "${IMAGE}" \
     calibrate \
       --traces /input/traces.json \
       --measured-energy /input/power.csv \
       --output /output/calibration.toml \
     > "${TMP_DIR}/calibrate.log" 2>&1; then
  ok "calibrate exited 0"
else
  cat "${TMP_DIR}/calibrate.log" | tail -10
  verdict="FAIL"
fi

if [ "${verdict}" != "FAIL" ]; then
  step "Inspect calibration TOML"
  if [ ! -s "${TMP_DIR}/calibration.toml" ]; then
    color_red "    fail: calibration.toml not produced"
    verdict="FAIL"
  elif ! grep -q "^\[calibration\]" "${TMP_DIR}/calibration.toml"; then
    color_red "    fail: calibration.toml missing [calibration] section header"
    verdict="FAIL"
  elif ! grep -q "^\[calibration.services\]" "${TMP_DIR}/calibration.toml"; then
    color_red "    fail: calibration.toml missing [calibration.services] section header"
    verdict="FAIL"
  else
    SERVICES_CALIBRATED=$(grep -cE '^"[a-z-]+-service" =' "${TMP_DIR}/calibration.toml" || echo 0)
    if [ "${SERVICES_CALIBRATED}" -ge 1 ]; then
      verdict="PASS"
      ok "calibration TOML well-formed, ${SERVICES_CALIBRATED} services calibrated"
      step "0.51.0 weighted proxy: the file records its weighting and each factor is energy over the weighted proxy"
      # factor = total_energy_kwh / (base x total_ops x mean_weight), and a
      # service calibrated on fewer than 1000 ops is named on stderr.
      if WEIGHTED="$(python3 - "${TMP_DIR}/calibration.toml" "${TMP_DIR}/calibrate.log" <<'PY'
import re, sys, tomllib
cal = tomllib.load(open(sys.argv[1], "rb"))["calibration"]
log = open(sys.argv[2], encoding="utf-8", errors="replace").read()
if cal.get("per_operation_coefficients") is not True:
    sys.exit("per_operation_coefficients is %r, want true (the default)" % cal.get("per_operation_coefficients"))
base = cal["base_energy_per_io_op_kwh"]
notes = []
for name, svc in cal["services"].items():
    missing = [k for k in ("total_ops", "total_energy_kwh", "mean_weight") if k not in svc]
    if missing:
        sys.exit("%s lacks %s" % (name, ", ".join(missing)))
    want = svc["total_energy_kwh"] / (base * svc["total_ops"] * svc["mean_weight"])
    if abs(svc["factor"] - want) > 0.01 * want + 0.005:
        sys.exit("%s factor %r, want %.4g from its totals" % (name, svc["factor"], want))
    if svc["total_ops"] < 1000 and ("service '%s' was calibrated on %d ops" % (name, svc["total_ops"])) not in log:
        sys.exit("%s calibrated on %d ops without the stderr warning" % (name, svc["total_ops"]))
    notes.append("%s %.1fx on %d ops, mean weight %.3f" % (name, svc["factor"], svc["total_ops"], svc["mean_weight"]))
print("; ".join(notes))
PY
)"; then
        ok "${WEIGHTED}"
      else
        verdict="FAIL"
        color_red "    fail: ${WEIGHTED:-weighted proxy check failed}"
      fi
    else
      verdict="FAIL"
      color_red "    fail: no service entries in calibration.toml"
    fi
  fi
fi

step "Write report"
{
  echo "# calibrate mode (energy coefficients)"
  echo
  echo "Date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Image: ${IMAGE}"
  echo "Trace fixture: ${TRACES_FIXTURE} ($(wc -c < "${TRACES_FIXTURE}" 2>/dev/null || echo 0) bytes, Jaeger format)"
  echo "Power CSV: ${TMP_DIR}/power.csv (60 seconds at 12.0 W constant)"
  echo
  echo "Command:"
  echo
  echo '```bash'
  echo "perf-sentinel calibrate \\"
  echo "  --traces traces.json \\"
  echo "  --measured-energy power.csv \\"
  echo "  --output calibration.toml"
  echo '```'
  echo
  echo "## Output"
  echo
  if [ -s "${TMP_DIR}/calibration.toml" ]; then
    echo '```toml'
    cat "${TMP_DIR}/calibration.toml"
    echo '```'
  else
    echo "(no output file produced)"
  fi
  echo
  echo "## Logs"
  echo
  echo '```'
  tail -20 "${TMP_DIR}/calibrate.log" 2>/dev/null || true
  echo '```'
  echo
  echo "**Verdict: ${verdict}**"
  echo
  echo "Note: \`calibrate\` produces energy coefficients from power"
  echo "measurements, not anti-pattern thresholds. The brief description"
  echo "of was incorrect on this point."
} > "${REPORT}"

if [ "${verdict}" = "PASS" ]; then
  ok "PASS, see ${REPORT}"
  exit 0
else
  die "${verdict}, see ${REPORT}"
fi
