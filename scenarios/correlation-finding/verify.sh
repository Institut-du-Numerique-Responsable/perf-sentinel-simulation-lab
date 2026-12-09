#!/usr/bin/env bash
# cross-trace correlation finding.
#
# Use case: the daemon's rolling-window correlator detects that span
# templates from one service systematically lead to span templates in a
# downstream service within a configurable lag window. Operators can
# query the live correlations via /api/correlations or the per-trace
# correlation findings via /api/findings.
#
# This scenario runs validate-findings, then paced cross-service traffic
# (scenarios/correlation-paced.js, one order-service N+1 messaging request
# every 6 s), and asserts the correlator publishes the order-service publish
# -> notification-service consumer pair. Since 0.52.0 a pair is published only
# when its stratified coincidence test passes (q <= fdr_alpha, 0.05): the
# dense validate-findings bursts co-occur by chance and no longer publish on
# their count alone, the paced requests leave the gaps the test needs.

set -euo pipefail

SCENARIO="correlation-finding"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
DAEMON_URL="${DAEMON_URL:-http://localhost:14318}"
LAB_ROOT="$(cd "$(dirname "$0")/../.." && pwd)"
TMP_DIR="/tmp/${SCENARIO}"
mkdir -p "${TMP_DIR}"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
die()  { color_red   "    error: $*"; cat "${REPORT}" 2>/dev/null || true; exit 1; }

verdict="UNKNOWN"

step "Probe daemon"
curl -fsS "${DAEMON_URL}/api/status" >/dev/null 2>&1 \
  || die "daemon not reachable at ${DAEMON_URL}, run scripts/port-forward.sh start"
ok "daemon reachable"
DAEMON_VERSION=$(curl -fsS "${DAEMON_URL}/api/status" | python3 -c "import sys, json; print(json.load(sys.stdin).get('version', '?'))")
DAEMON_IMAGE=$(kubectl -n observability get deploy/perf-sentinel-daemon \
  -o jsonpath='{.spec.template.spec.containers[0].image}' 2>/dev/null || echo '?')
ok "daemon ${DAEMON_VERSION} on ${DAEMON_IMAGE}"

step "Generate dense cross-service traffic (validate-findings via k6)"
# The 12 anti-pattern bursts. Their pairs co-occur by chance as much as by
# coupling, so the q-value gate is expected to hold them back; they stay as
# the background the paced pair has to stand out from.
make -C "${LAB_ROOT}" validate-findings >/dev/null 2>&1 || true
ok "validate-findings done (12 scenarios)"

step "Paced cross-service traffic (correlation-paced.js, 25 requests 6 s apart)"
"${LAB_ROOT}/scripts/correlation-paced.sh" || die "correlation-paced did not complete"
ok "paced traffic sent"

step "Wait 45 s for the last traces to close (trace_ttl_ms 30 s) and the snapshot to rebuild"
sleep 45
ok "wait complete"

step "Query /api/correlations"
curl -fsS "${DAEMON_URL}/api/correlations" > "${TMP_DIR}/correlations.json"
TOTAL=$(python3 -c "
import json
data = json.load(open('${TMP_DIR}/correlations.json'))
print(len(data) if isinstance(data, list) else 0)
")
ok "/api/correlations returned ${TOTAL} entries"

step "Assert the q-value gate, the coupled pair and the grouping contract"
read -r GATED COUPLED GROUPED SAME_GROUP LEGACY_FIELDS < <(python3 -c "
import json
data = json.load(open('${TMP_DIR}/correlations.json'))
gated = [c for c in data if c.get('q_value') is not None and c['q_value'] <= 0.05
         and c.get('approximate') is False]
coupled = [c for c in gated if
    (c['source'].get('service'), c['source'].get('finding_type')) == ('order-service', 'n_plus_one_messaging') and
    (c['target'].get('service'), c['target'].get('finding_type')) == ('notification-service', 'n_plus_one_sql')]
grouped = [c for c in data if all(
    endpoint.get('grouping_key') and endpoint.get('grouping_value')
    for endpoint in (c.get('source', {}), c.get('target', {})))]
same = [c for c in grouped if
    c['source']['grouping_key'] == c['target']['grouping_key'] and
    c['source']['grouping_value'] == c['target']['grouping_value']]
legacy = sum('namespace' in endpoint for c in data for endpoint in (c.get('source', {}), c.get('target', {})))
print(len(gated), len(coupled), len(grouped), len(same), legacy)
")
ok "${GATED}/${TOTAL} entries carry q_value <= 0.05 and approximate false"
ok "${COUPLED} order-service n_plus_one_messaging -> notification-service n_plus_one_sql"
ok "${GROUPED}/${TOTAL} carry grouping_key/grouping_value; ${SAME_GROUP} stay within one grouping"

step "Top 3 correlation entries (the API lists them by q-value)"
TOP_LIST=$(python3 -c "
import json
def fmt(d):
    if not isinstance(d, dict): return str(d)[:40]
    svc = d.get('service', '?')
    tpl = d.get('template', '?')[:30]
    return f'{svc}:{tpl}'
data = json.load(open('${TMP_DIR}/correlations.json'))
top = data[:3]
out = []
for c in top:
    src = fmt(c.get('source'))
    tgt = fmt(c.get('target'))
    conf = c.get('confidence', 0)
    co = c.get('co_occurrence_count', 0)
    lag = c.get('median_lag_ms', 0)
    q = c.get('q_value')
    exp = c.get('expected_co_occurrences')
    out.append(f'  {src} -> {tgt}: confidence={conf:.2f} co_occ={co} expected={exp} q={q} lag={lag}ms')
print(chr(10).join(out))
")
echo "${TOP_LIST}"

if [ "${TOTAL}" -ge 1 ] && [ "${GATED}" = "${TOTAL}" ] && [ "${COUPLED}" -ge 1 ] \
   && [ "${GROUPED}" = "${TOTAL}" ] && [ "${SAME_GROUP}" = "${TOTAL}" ] \
   && [ "${LEGACY_FIELDS}" = "0" ]; then
  verdict="PASS"
else
  verdict="FAIL"
  color_red "    fail: no published coupled pair, or an entry without q_value <= 0.05 and approximate false"
fi

step "Write report"
{
  echo "# cross-trace correlation finding"
  echo
  echo "Date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Daemon: ${DAEMON_URL} (${DAEMON_VERSION})"
  echo "Image: ${DAEMON_IMAGE}"
  echo
  echo "The daemon's rolling-window correlator (\`[daemon.correlation]\` in"
  echo "\`config.toml\`, \`window_minutes = 5\`, \`lag_threshold_ms = 5000\`,"
  echo "\`min_co_occurrences = 2\`) tracks span templates that co-occur across"
  echo "traces and publishes on \`/api/correlations\` the pairs whose"
  echo "stratified coincidence test passes (q <= \`fdr_alpha\`, 0.05)."
  echo
  echo "## Live correlations"
  echo
  echo "- total entries: ${TOTAL}"
  echo "- entries with q_value <= 0.05 and approximate false: ${GATED}/${TOTAL}"
  echo "- order-service n_plus_one_messaging -> notification-service n_plus_one_sql: ${COUPLED}"
  echo "- entries with grouping_key/grouping_value: ${GROUPED}/${TOTAL}"
  echo "- entries staying within one grouping: ${SAME_GROUP}/${TOTAL}"
  echo "- legacy namespace fields: ${LEGACY_FIELDS}"
  echo
  echo "Top entries:"
  echo
  echo '```'
  echo "${TOP_LIST}"
  echo '```'
  echo
  echo "**Verdict: ${verdict}**"
} > "${REPORT}"

if [ "${verdict}" = "PASS" ]; then
  ok "PASS, see ${REPORT}"
  exit 0
else
  die "${verdict}, see ${REPORT}"
fi
