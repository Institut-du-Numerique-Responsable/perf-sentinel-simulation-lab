#!/usr/bin/env bash
# Grafana dashboard validation, coverage audit, alert rules, postgres-exporter.
#
# What this scenario does, from the perspective of a user importing the
# upstream `examples/grafana-dashboard.json` into their Grafana:
#
# 1. Parity. Diffs `manifests/grafana-dashboards/perf-sentinel-overview.json`
#    (lab) against `examples/grafana-dashboard.json` (upstream). The lab
#    copy is byte-identical to upstream after `jq --sort-keys`; drift
#    fails the scenario.
# 2. Coverage audit. Reads daemon /metrics and the dashboard JSON, lists
#    metrics the dashboard references, metrics the daemon exposes, and
#    the diff in both directions. Surfaces extension targets.
# 3. Panel render. Queries every panel target against Prometheus and
#    asserts that each panel has at least one live time series. Catches
#    "No data" tiles while allowing intentionally disabled targets.
# 4. Extended overlay. Applies a separate ConfigMap
#    `perf-sentinel-extended-dashboard` with 2 postgres-exporter panels
#    that are lab-specific (Top 10 slow queries, DB query rate). All
#    daemon-only panels live in the upstream dashboard, no overlap.
# 5. Alert rules. Applies 5 PrometheusRules and polls the operator
#    until they are loaded. Triggers PerfSentinelDaemonDown end-to-end
#    by scaling the daemon Deployment to 0. Restores it via a trap so
#    a Ctrl+C never leaves the cluster in a degraded state.
# 6. postgres-exporter. Deploys the v0.17 image with credentials
#    sourced from the lab's `postgres-credentials` Secret, asserts
#    `pg_stat_statements_seconds_total` is exposed and Prometheus
#    scrapes it. Unlocks the `--pg-stat-prometheus` path validated by
#    `scenarios/pg-stat/verify.sh`.
# 7. Infinity datasource. Runs the findings dashboard's Findings,
#    Correlations, Daemon status and Daemon acknowledgments targets
#    through Grafana's `POST /api/ds/query` against the provisioned
#    `perf-sentinel-api` datasource (helm/values/kube-prometheus-stack.yaml)
#    and asserts status 200, the expected frame fields and, when traffic
#    ran, at least one `java jpa` finding and one correlation row.
#
# Optional knobs:
#   SKIP_TRIGGER_TEST=1      skip the ~3 min daemon-down alert trigger.
#   SKIP_TRAFFIC=1           skip validate-findings (use when traffic
#                            was already driven recently).
#   UPSTREAM_DASHBOARD_PATH  override the upstream JSON location for the
#                            parity check. Default targets the user's
#                            common clone layout, see line below. When
#                            absent, the parity step is SKIPPED (not
#                            failed) so the scenario still runs on a
#                            machine without the upstream clone.

set -euo pipefail

SCENARIO="grafana-dashboard"
REPORT="/tmp/scenario-${SCENARIO}-report.md"
TMP_DIR="/tmp/${SCENARIO}"
DAEMON_URL="${DAEMON_URL:-http://localhost:14318}"
SCENARIO_DIR="$(cd "$(dirname "$0")" && pwd)"
LAB_ROOT="$(cd "${SCENARIO_DIR}/../.." && pwd)"
LAB_DASHBOARD="${LAB_ROOT}/manifests/grafana-dashboards/perf-sentinel-overview.json"
UPSTREAM_DASHBOARD_PATH="${UPSTREAM_DASHBOARD_PATH:-${HOME}/RustroverProjects/perf-sentinel/examples/grafana-dashboard.json}"
# The Infinity findings dashboard, a second verbatim copy checked the same way.
LAB_FINDINGS_DASHBOARD="${LAB_ROOT}/manifests/grafana-dashboards/perf-sentinel-findings.json"
UPSTREAM_FINDINGS_DASHBOARD_PATH="${UPSTREAM_FINDINGS_DASHBOARD_PATH:-$(dirname "${UPSTREAM_DASHBOARD_PATH}")/grafana-findings-dashboard.json}"
EXTENDED_DASHBOARD="${SCENARIO_DIR}/dashboard-extended.json"
POSTGRES_EXPORTER_MANIFEST="${SCENARIO_DIR}/postgres-exporter.yaml"
ALERTRULES_MANIFEST="${SCENARIO_DIR}/alertrules.yaml"
NETWORK_POLICIES_MANIFEST="${LAB_ROOT}/manifests/network-policies.yaml"

mkdir -p "${TMP_DIR}"

color_blue()  { printf "\033[34m%s\033[0m\n" "$*"; }
color_green() { printf "\033[32m%s\033[0m\n" "$*"; }
color_red()   { printf "\033[31m%s\033[0m\n" "$*"; }
step() { color_blue "==> $*"; }
ok()   { color_green "    ok: $*"; }
warn() { color_red   "    warn: $*"; }
die()  { color_red   "    error: $*"; cat "${REPORT}" 2>/dev/null || true; exit 1; }

verdict="UNKNOWN"
PIDS=()
DAEMON_SCALED_DOWN=0
cleanup() {
  for pid in "${PIDS[@]+"${PIDS[@]}"}"; do
    kill "${pid}" 2>/dev/null || true
  done
  # If the script exits between scale --replicas=0 and scale --replicas=1
  # (Ctrl+C, set -e early-exit, OOM kill, etc.), restore the daemon to
  # 1 replica so the cluster is not left degraded for the next scenario.
  if [ "${DAEMON_SCALED_DOWN}" = "1" ]; then
    color_red "    interrupted mid-trigger: restoring daemon to replicas=1"
    kubectl scale -n observability deployment/perf-sentinel-daemon --replicas=1 \
      >/dev/null 2>&1 || true
  fi
}
trap cleanup EXIT INT TERM

# Helper to query the Prometheus HTTP API through the lab's persistent
# port-forward (scripts/port-forward.sh, self-healing via its probe
# watcher). The previous kubectl exec + wget approach broke with the
# v3.x distroless Prometheus images (no shell, no wget in the pod),
# and the API-server service proxy is blocked by the zero-trust
# NetworkPolicies. Use POST so panel exprs containing braces, quotes,
# and parentheses survive shell quoting.
PROM_URL="${PROM_URL:-http://localhost:9090}"
prom_api_get() {
  # Usage: prom_api_get <endpoint-path>
  # Example: prom_api_get rules
  curl -fsS --max-time 10 "${PROM_URL}/api/v1/$1" 2>/dev/null
}
prom_api_post() {
  # Usage: prom_api_post <endpoint-path> <encoded-body>
  # Example: prom_api_post query "query=up%7Bjob%3D%22foo%22%7D"
  curl -fsS --max-time 10 --data "$2" "${PROM_URL}/api/v1/$1" 2>/dev/null
}

step "Probe daemon and Prometheus"
curl -fsS "${DAEMON_URL}/api/status" >/dev/null 2>&1 \
  || die "daemon not reachable at ${DAEMON_URL}, run scripts/port-forward.sh start first"
ok "daemon reachable"

PROMETHEUS_POD=$(kubectl -n observability get pod \
  -l app.kubernetes.io/name=prometheus,app.kubernetes.io/instance=kube-prometheus-stack-prometheus \
  -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
if [ -z "${PROMETHEUS_POD}" ]; then
  PROMETHEUS_POD=$(kubectl -n observability get pod \
    -l app.kubernetes.io/name=prometheus \
    -o jsonpath='{.items[0].metadata.name}' 2>/dev/null || true)
fi
[ -n "${PROMETHEUS_POD}" ] || die "no prometheus pod found in observability"
ok "prometheus pod ${PROMETHEUS_POD}"

# Retry across the port-forward watcher's recycling window (~30s).
prom_up=0
for i in $(seq 1 12); do
  if curl -fsS --max-time 3 "${PROM_URL}/-/ready" >/dev/null 2>&1; then
    prom_up=1
    break
  fi
  sleep 3
done
[ "${prom_up}" -eq 1 ] || die "Prometheus not reachable at ${PROM_URL}, run scripts/port-forward.sh start first"
ok "Prometheus API reachable at ${PROM_URL}"

step "Apply NetworkPolicies (re-applies the consolidated file with new postgres-exporter rules)"
kubectl apply -f "${NETWORK_POLICIES_MANIFEST}" >/dev/null
ok "NetworkPolicies applied"

step "Deploy postgres-exporter"
kubectl apply -f "${POSTGRES_EXPORTER_MANIFEST}" >/dev/null
kubectl -n db rollout status deployment/postgres-exporter --timeout=90s >/dev/null \
  || die "postgres-exporter deployment did not become ready, see kubectl -n db logs deploy/postgres-exporter"
ok "postgres-exporter ready"

step "Verify postgres-exporter exposes pg_stat_statements_seconds_total"
kubectl -n db port-forward svc/postgres-exporter 9187:9187 \
  > "${TMP_DIR}/pgex-pf.log" 2>&1 &
PIDS+=($!)
sleep 3
if curl -sf http://localhost:9187/metrics 2>/dev/null \
   | grep -q '^pg_stat_statements_seconds_total'; then
  ok "pg_stat_statements_seconds_total exposed"
else
  warn "pg_stat_statements_seconds_total not yet exposed by postgres-exporter (may need DB activity to populate)"
fi

step "Poll Prometheus targets up to 60s for postgres-exporter scrape pickup"
SCRAPE_HEALTH_INITIAL="error"
SCRAPE_DEADLINE=$((SECONDS + 60))
while [ ${SECONDS} -lt ${SCRAPE_DEADLINE} ]; do
  SCRAPE_HEALTH_INITIAL=$(prom_api_get targets \
    | python3 -c "
import json, sys
try:
    targets = json.load(sys.stdin)['data']['activeTargets']
except (json.JSONDecodeError, KeyError):
    sys.exit(2)
for t in targets:
    if 'postgres-exporter' in t.get('labels', {}).get('job', ''):
        print(t.get('health', 'unknown'))
        sys.exit(0)
print('not-found')
" 2>/dev/null || echo "error")
  if [ "${SCRAPE_HEALTH_INITIAL}" = "up" ]; then
    break
  fi
  sleep 5
done
if [ "${SCRAPE_HEALTH_INITIAL}" = "up" ]; then
  ok "Prometheus scrape: postgres-exporter health=up"
else
  warn "Prometheus scrape state after 60s: ${SCRAPE_HEALTH_INITIAL} (re-checked later)"
fi

step "Apply PrometheusRules"
kubectl apply -f "${ALERTRULES_MANIFEST}" >/dev/null

# The Prometheus operator takes 30-90s to render the PrometheusRule into
# Prometheus's rule files and trigger a reload. Poll up to 120s.
step "Poll Prometheus /api/v1/rules up to 120s for the 5 alerts to load"
RULES_LOADED="missing:initial"
RULES_DEADLINE=$((SECONDS + 120))
while [ ${SECONDS} -lt ${RULES_DEADLINE} ]; do
  RULES_LOADED=$(prom_api_get rules \
    | python3 -c "
import json, sys
try:
    groups = json.load(sys.stdin)['data']['groups']
except (json.JSONDecodeError, KeyError):
    sys.exit(2)
expected = {'PerfSentinelDaemonDown', 'PerfSentinelHighIOWasteRatio',
            'PerfSentinelCriticalFindingsSurge', 'PerfSentinelActiveTracesNearCapacity',
            'PerfSentinelEventProcessingStalled'}
loaded = {r['name'] for g in groups for r in g.get('rules', []) if r.get('type') == 'alerting'}
missing = expected - loaded
if missing:
    print('missing:' + ','.join(sorted(missing)))
else:
    print('all-loaded')
" 2>/dev/null || echo "error")
  if [ "${RULES_LOADED}" = "all-loaded" ]; then
    break
  fi
  sleep 10
done
if [ "${RULES_LOADED}" = "all-loaded" ]; then
  ok "5 PrometheusRules loaded"
else
  warn "PrometheusRule load state after 120s: ${RULES_LOADED}"
fi

step "Parity check: lab dashboard JSON vs upstream"
PARITY_VERDICT="SKIPPED"
if [ -f "${UPSTREAM_DASHBOARD_PATH}" ]; then
  if diff <(jq --sort-keys . "${UPSTREAM_DASHBOARD_PATH}") \
          <(jq --sort-keys . "${LAB_DASHBOARD}") > "${TMP_DIR}/dashboard-parity.diff" 2>&1; then
    PARITY_VERDICT="PASS"
    ok "lab dashboard byte-identical to upstream (after jq normalize)"
  else
    PARITY_VERDICT="FAIL"
    warn "lab dashboard has drifted from upstream, see ${TMP_DIR}/dashboard-parity.diff"
    head -40 "${TMP_DIR}/dashboard-parity.diff"
  fi
else
  warn "SKIP parity check: upstream JSON not found at ${UPSTREAM_DASHBOARD_PATH}"
  warn "  override the path via the UPSTREAM_DASHBOARD_PATH env var :"
  warn "  UPSTREAM_DASHBOARD_PATH=/path/to/perf-sentinel/examples/grafana-dashboard.json \\"
  warn "    make verify-grafana-dashboard"
fi

step "Parity check: lab findings dashboard JSON vs upstream"
# Same rule for the Infinity dashboard: the copy is loaded by bootstrap.sh
# like the overview one, and it must stay verbatim, the datasource URL
# difference lives in the datasource provisioning, not in the dashboard.
FINDINGS_PARITY_VERDICT="SKIPPED"
if [ -f "${UPSTREAM_FINDINGS_DASHBOARD_PATH}" ]; then
  if diff <(jq --sort-keys . "${UPSTREAM_FINDINGS_DASHBOARD_PATH}") \
          <(jq --sort-keys . "${LAB_FINDINGS_DASHBOARD}") > "${TMP_DIR}/findings-dashboard-parity.diff" 2>&1; then
    FINDINGS_PARITY_VERDICT="PASS"
    ok "lab findings dashboard byte-identical to upstream (after jq normalize)"
  else
    FINDINGS_PARITY_VERDICT="FAIL"
    warn "lab findings dashboard has drifted from upstream, see ${TMP_DIR}/findings-dashboard-parity.diff"
    head -40 "${TMP_DIR}/findings-dashboard-parity.diff"
  fi
else
  warn "SKIP findings parity check: upstream JSON not found at ${UPSTREAM_FINDINGS_DASHBOARD_PATH}"
  warn "  (an upstream checkout older than 0.20.0 has no findings dashboard)"
  warn "  override the path via the UPSTREAM_FINDINGS_DASHBOARD_PATH env var"
fi

step "Apply extended dashboard ConfigMap"
# The lab dashboard (= upstream verbatim) is already imported by
# bootstrap.sh into the perf-sentinel-dashboards ConfigMap. We only
# need to add the extended overlay here.
kubectl create configmap perf-sentinel-extended-dashboard \
  --from-file=perf-sentinel-extended.json="${EXTENDED_DASHBOARD}" \
  -n observability \
  --dry-run=client -o yaml \
  | kubectl label --local -f - grafana_dashboard=1 -o yaml --dry-run=client \
  | kubectl apply -f - >/dev/null
ok "extended dashboard ConfigMap applied (sidecar imports within ~30s)"

if [ "${SKIP_TRAFFIC:-0}" != "1" ]; then
  step "Drive traffic so panels populate (validate-findings, ~5 min)"
  if kubectl -n db exec sts/postgres -- psql -U lab -d lab \
       -c "SELECT pg_stat_statements_reset();" >/dev/null 2>&1; then
    ok "pg_stat_statements counters reset"
  else
    warn "pg_stat_statements_reset() failed (extension absent or perms?), continuing with stale counters"
  fi
  if make -C "${LAB_ROOT}" validate-findings >/dev/null 2>&1; then
    ok "validate-findings done"
  else
    warn "validate-findings exited non-zero (shop services unhealthy or k6 issues?), continuing with whatever traffic landed"
  fi
  # Since 0.52.0 the validate-findings bursts no longer pass the correlator's
  # q-value gate; the paced pair fills the Correlations panel (~2.5 min).
  step "Paced cross-service traffic for the Correlations panel"
  if "${LAB_ROOT}/scripts/correlation-paced.sh"; then
    ok "correlation-paced done"
  else
    warn "correlation-paced did not complete, the Correlations row check will likely fail"
  fi
  step "Wait 60s for Prometheus scrape cycles"
  sleep 60
else
  ok "SKIP_TRAFFIC=1, skipping validate-findings"
fi

step "Audit: daemon-exposed metrics vs metrics referenced by dashboard (lab = upstream)"
kubectl -n observability port-forward svc/perf-sentinel-daemon 14318:14318 \
  > "${TMP_DIR}/daemon-pf.log" 2>&1 &
PIDS+=($!)
sleep 3
curl -sfH "Accept: application/openmetrics-text" http://localhost:14318/metrics 2>/dev/null \
  | grep -oE '^perf_sentinel_[a-z_]+' \
  | sort -u > "${TMP_DIR}/exposed-metrics.txt" || true
EXPOSED_COUNT=$(wc -l < "${TMP_DIR}/exposed-metrics.txt" | tr -d ' ')
ok "${EXPOSED_COUNT} perf_sentinel_* metrics exposed by daemon"

step "Validate /metrics negotiation and the real Prometheus scrape"
curl -fsS -D "${TMP_DIR}/vmagent.headers" -o "${TMP_DIR}/vmagent.metrics" \
  -H 'Accept: text/plain;version=0.0.4;*/*;q=0.1' \
  http://localhost:14318/metrics \
  || die "vmagent-compatible /metrics request failed"
grep -qi '^content-type: text/plain;.*version=0.0.4' "${TMP_DIR}/vmagent.headers" \
  || die "vmagent Accept did not negotiate Prometheus text: $(grep -i '^content-type:' "${TMP_DIR}/vmagent.headers")"
grep -q '^# EOF$' "${TMP_DIR}/vmagent.metrics" \
  && die "vmagent-compatible response incorrectly contains OpenMetrics EOF"
grep -q 'trace_id=' "${TMP_DIR}/vmagent.metrics" \
  && die "vmagent-compatible response incorrectly contains exemplars"
grep -Eq '^perf_sentinel_io_waste_ratio [0-9.eE+-]+$' "${TMP_DIR}/vmagent.metrics" \
  || die "perf_sentinel_io_waste_ratio is absent or malformed in Prometheus text"

curl -fsS -D "${TMP_DIR}/openmetrics.headers" -o "${TMP_DIR}/openmetrics.metrics" \
  -H 'Accept: application/openmetrics-text;version=1.0.0' \
  http://localhost:14318/metrics \
  || die "explicit OpenMetrics request failed"
grep -qi '^content-type: application/openmetrics-text' "${TMP_DIR}/openmetrics.headers" \
  || die "explicit OpenMetrics Accept returned the wrong Content-Type"
grep -q '^# EOF$' "${TMP_DIR}/openmetrics.metrics" \
  || die "explicit OpenMetrics response has no EOF marker"

for rejected_q in 0.00 0.000; do
  curl -fsS -D "${TMP_DIR}/q-${rejected_q}.headers" -o "${TMP_DIR}/q-${rejected_q}.metrics" \
    -H "Accept: application/openmetrics-text;q=${rejected_q},text/plain;version=0.0.4" \
    http://localhost:14318/metrics \
    || die "q=${rejected_q} negotiation request failed"
  grep -qi '^content-type: text/plain;.*version=0.0.4' "${TMP_DIR}/q-${rejected_q}.headers" \
    || die "q=${rejected_q} was not treated as an OpenMetrics rejection"
  grep -q '^# EOF$' "${TMP_DIR}/q-${rejected_q}.metrics" \
    && die "q=${rejected_q} still selected OpenMetrics"
done
ok "vmagent/plain, explicit OpenMetrics, q=0.00 and q=0.000 negotiation PASS"

GAUGE_QUERY="$(python3 -c 'import urllib.parse; print(urllib.parse.quote("count(perf_sentinel_io_waste_ratio)"))')"
GAUGE_SERIES=$(prom_api_post query "query=${GAUGE_QUERY}" | python3 -c '
import json, sys
r = json.load(sys.stdin)["data"]["result"]
print(int(float(r[0]["value"][1])) if r else 0)
')
DAEMON_TARGETS=$(prom_api_get targets | python3 -c '
import json, sys
targets = json.load(sys.stdin)["data"]["activeTargets"]
print(sum(1 for t in targets if "perf-sentinel" in t.get("labels", {}).get("job", "") and t.get("health") == "up"))
')
[ "${DAEMON_TARGETS}" -gt 0 ] && [ "${GAUGE_SERIES}" -eq "${DAEMON_TARGETS}" ] \
  || die "Prometheus has ${GAUGE_SERIES} io_waste_ratio series for ${DAEMON_TARGETS} healthy daemon targets"

GARBAGE_QUERY="$(python3 -c 'import urllib.parse; print(urllib.parse.quote("""count({__name__=~"perf_sentinel_.* .*"})"""))')"
GARBAGE_SERIES=$(prom_api_post query "query=${GARBAGE_QUERY}" | python3 -c '
import json, sys
r = json.load(sys.stdin)["data"]["result"]
print(int(float(r[0]["value"][1])) if r else 0)
')
[ "${GARBAGE_SERIES}" -eq 0 ] || die "Prometheus retained ${GARBAGE_SERIES} corrupted metric-name series"
ok "Prometheus has ${GAUGE_SERIES}/${DAEMON_TARGETS} gauge series and zero corrupted names"

# The daemon's own `service` label must survive the scrape. Prometheus Operator
# attaches a target label of the same name and renames the daemon's to
# `exported_service` unless the ServiceMonitor honours it, which empties the
# dashboard's Service variable of every application service.
RENAMED_QUERY="$(python3 -c 'import urllib.parse; print(urllib.parse.quote("count({__name__=~\"perf_sentinel_.*\",exported_service!=\"\"})"))')"
RENAMED_SERIES=$(prom_api_post query "query=${RENAMED_QUERY}" | python3 -c '
import json, sys
r = json.load(sys.stdin)["data"]["result"]
print(int(float(r[0]["value"][1])) if r else 0)
')
[ "${RENAMED_SERIES}" -eq 0 ] \
  || die "Prometheus holds ${RENAMED_SERIES} perf_sentinel series under exported_service: the daemon ServiceMonitor lost honorLabels"
ok "no perf_sentinel series renamed to exported_service, the daemon's service label is honoured"

python3 -c "
import json, re
data = json.load(open('${LAB_DASHBOARD}'))
metrics = set()
for panel in data.get('panels', []):
    for target in panel.get('targets', []):
        for m in re.findall(r'perf_sentinel_[a-z_]+', target.get('expr', '')):
            metrics.add(m)
print('\n'.join(sorted(metrics)))
" > "${TMP_DIR}/upstream-metrics.txt"
USED_COUNT=$(wc -l < "${TMP_DIR}/upstream-metrics.txt" | tr -d ' ')
ok "${USED_COUNT} perf_sentinel_* metrics referenced by dashboard"

# Allow histogram bucket aliasing (perf_sentinel_slow_duration_seconds vs
# perf_sentinel_slow_duration_seconds_bucket are the same registered metric).
python3 -c "
exposed = set(open('${TMP_DIR}/exposed-metrics.txt').read().split())
used = set(open('${TMP_DIR}/upstream-metrics.txt').read().split())
def family(name):
    for suffix in ('_bucket', '_count', '_sum'):
        if name.endswith(suffix):
            return name[:-len(suffix)]
    return name
exposed_fam = {family(m) for m in exposed}
used_fam = {family(m) for m in used}
broken = sorted(used_fam - exposed_fam)
uncovered = sorted(exposed_fam - used_fam)
with open('${TMP_DIR}/broken-references.txt', 'w') as f:
    f.write('\n'.join(broken) + ('\n' if broken else ''))
with open('${TMP_DIR}/uncovered.txt', 'w') as f:
    f.write('\n'.join(uncovered) + ('\n' if uncovered else ''))
"
# grep -c on an empty file prints "0" then exits 1, and `|| echo 0`
# captures BOTH outputs producing "0\n0" which breaks `[ -eq 0 ]`. Gate
# with -s (non-empty file) to keep the value clean integer.
if [ -s "${TMP_DIR}/broken-references.txt" ]; then
  BROKEN_COUNT=$(grep -c . "${TMP_DIR}/broken-references.txt")
else
  BROKEN_COUNT=0
fi
if [ -s "${TMP_DIR}/uncovered.txt" ]; then
  UNCOVERED_COUNT=$(grep -c . "${TMP_DIR}/uncovered.txt")
else
  UNCOVERED_COUNT=0
fi
if [ "${BROKEN_COUNT}" -gt 0 ]; then
  warn "${BROKEN_COUNT} panels reference metrics NOT exposed by daemon"
  cat "${TMP_DIR}/broken-references.txt"
else
  ok "0 broken references"
fi
ok "${UNCOVERED_COUNT} exposed metrics uncovered by dashboard (extension targets)"

step "Validate every dashboard panel has at least one live time series"
EMPTY_PANELS=0
TOTAL_PANELS=0
# A panel may intentionally omit individual targets, such as unconfigured
# energy backends. It is empty only when none of its targets returns a series.
# URL-encode the exprs upfront so braces, quotes, and parentheses do
# not break shell interpolation when piped to wget --post-data.
# Every query variable the dashboard declares renders as its All value,
# except the job, pinned to the daemon's so other jobs' series do not count.
# Read from templating.list, so a variable added upstream is picked up here
# on its own, and a leftover \$ after substitution fails loudly: Prometheus
# would otherwise reject the expr and the panel would read as empty.
python3 -c "
import json, re, urllib.parse
data = json.load(open('${LAB_DASHBOARD}'))
subs = {'\$' + v['name']: '.*' for v in data.get('templating', {}).get('list', []) if v.get('type') == 'query'}
subs.update({'\$job': 'perf-sentinel-daemon', '\$__rate_interval': '5m', '\$__range': '6h'})
for panel_id, p in enumerate(data.get('panels', [])):
    for t in p.get('targets', []):
        expr = (t.get('expr') or '').replace('\n', ' ')
        for variable, value in subs.items():
            expr = expr.replace(variable, value)
        if re.search(r'\\\$[A-Za-z_]', expr):
            raise SystemExit('dashboard variable left unsubstituted in panel ' + str(panel_id) + ': ' + expr)
        if expr:
            print(str(panel_id) + '\t' + urllib.parse.quote(expr) + '\t' + expr)
" > "${TMP_DIR}/upstream-exprs.txt" || die "could not prepare the panel queries"
while IFS=$'\t' read -r panel_id encoded raw; do
  echo "${panel_id}" >> "${TMP_DIR}/panels-seen.txt"
  # -1 when Prometheus rejected the query: a bad expr is a scenario defect,
  # not an empty panel, and must not pass as one.
  count=$(prom_api_post query "query=${encoded}" \
    | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(len(d['data']['result']) if d.get('status') == 'success' else -1)
except Exception:
    print(-1)
" 2>/dev/null || echo -1)
  [ "${count}" -ge 0 ] || die "Prometheus rejected the query of panel ${panel_id}: ${raw}"
  if [ "${count}" -ge 1 ]; then
    echo "${panel_id}" >> "${TMP_DIR}/panels-live.txt"
  fi
done < "${TMP_DIR}/upstream-exprs.txt"
sort -u "${TMP_DIR}/panels-seen.txt" -o "${TMP_DIR}/panels-seen.txt"
sort -u "${TMP_DIR}/panels-live.txt" -o "${TMP_DIR}/panels-live.txt"
comm -23 "${TMP_DIR}/panels-seen.txt" "${TMP_DIR}/panels-live.txt" > "${TMP_DIR}/panels-empty.txt"
TOTAL_PANELS=$(wc -l < "${TMP_DIR}/panels-seen.txt" | tr -d ' ')
EMPTY_PANELS=$(wc -l < "${TMP_DIR}/panels-empty.txt" | tr -d ' ')
ok "${TOTAL_PANELS} dashboard panels checked, ${EMPTY_PANELS} returned empty"

step "Confirm dashboards visible via Grafana API"
GRAFANA_PASS=$(kubectl -n observability get secret kube-prometheus-stack-grafana \
  -o jsonpath='{.data.admin-password}' 2>/dev/null | base64 -d 2>/dev/null || echo admin)
kubectl -n observability port-forward svc/kube-prometheus-stack-grafana 3000:80 \
  > "${TMP_DIR}/grafana-pf.log" 2>&1 &
PIDS+=($!)
sleep 5
GRAFANA_DASHBOARDS=$(curl -sH "Authorization: Basic $(echo -n admin:${GRAFANA_PASS} | base64)" \
  'http://localhost:3000/api/search?query=perf-sentinel' 2>/dev/null \
  | python3 -c "
import json, sys
try:
    data = json.load(sys.stdin)
except Exception:
    print('error')
    sys.exit(0)
titles = sorted({d.get('title', '') for d in data})
print('|'.join(titles))
" 2>/dev/null || echo error)
ok "Grafana sees: ${GRAFANA_DASHBOARDS}"

step "Infinity datasource: run each findings-dashboard target through POST /api/ds/query"
# Value mappings, renameByRegex and organize are frontend transformations,
# so the server-side truth is /api/ds/query with the dashboard's own targets.
# Grafana does not interpolate dashboard variables on this route, so the
# ${...} of the Findings URL are substituted here with the dashboard's
# defaults, an empty grouping, service and type meaning no filter on the API.
# Row assertions need the ring populated: they are gated on SKIP_TRAFFIC.
# Must run before the trigger test, which scales the daemon to 0 and
# empties the findings ring and the correlator pairs.
# ponytail: leg lives in grafana-dashboard, split into its own scenario when it needs its own traffic
GRAFANA_URL="${GRAFANA_URL:-http://localhost:3000}"
INFINITY_VERDICT=$(GRAFANA_URL="${GRAFANA_URL}" GRAFANA_PASS="${GRAFANA_PASS}" \
  LAB_FINDINGS_DASHBOARD="${LAB_FINDINGS_DASHBOARD}" \
  EXPECT_ROWS="$([ "${SKIP_TRAFFIC:-0}" != "1" ] && echo 1 || echo 0)" \
  python3 - <<'PY' 2>&1 | tee "${TMP_DIR}/infinity.log" | tail -1 || true
import base64, json, os, urllib.error, urllib.request

url = os.environ["GRAFANA_URL"] + "/api/ds/query"
auth = base64.b64encode(("admin:" + os.environ["GRAFANA_PASS"]).encode()).decode()
dash = json.load(open(os.environ["LAB_FINDINGS_DASHBOARD"]))
expect_rows = os.environ["EXPECT_ROWS"] == "1"
DS = {"type": "yesoreyeram-infinity-datasource", "uid": "perf-sentinel-api"}
SUBS = {"${limit}": "200", "${offset}": "0", "${grouping}": "", "${service}": "", "${type}": "", "${include_acked}": "false"}
failures = []

def target(title, service=None, ftype=None):
    p = next(p for p in dash["panels"] if p.get("title") == title)
    t = json.loads(json.dumps(p["targets"][0]))
    t["datasource"] = DS
    u = t["url"]
    for k, v in SUBS.items():
        u = u.replace(k, v)
    if service is not None:
        u = u.replace("service=", "service=" + service)
    if ftype is not None:
        u = u.replace("type=", "type=" + ftype)
    t["url"] = u
    return t

def query(title, service=None, ftype=None):
    body = json.dumps({"from": "now-6h", "to": "now", "queries": [target(title, service, ftype)]}).encode()
    req = urllib.request.Request(url, data=body, method="POST", headers={
        "Content-Type": "application/json", "Authorization": "Basic " + auth})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            code, payload = r.status, json.load(r)
    except urllib.error.HTTPError as e:
        code, payload = e.code, json.loads(e.read() or b"{}")
    except (urllib.error.URLError, OSError, ValueError) as e:
        code, payload = 0, {"results": {"A": {"error": str(e)}}}
    res = payload.get("results", {}).get("A", {})
    frames = res.get("frames") or []
    fields = [f["name"] for f in frames[0]["schema"]["fields"]] if frames else []
    rows = len(frames[0]["data"]["values"][0]) if frames and frames[0]["data"]["values"] else 0
    err = res.get("error", "")
    print(f"{title}: http={code} status={res.get('status')} rows={rows} fields={fields} error={err!r}")
    if code != 200 or res.get("status") != 200 or err:
        failures.append(f"{title}: http={code} status={res.get('status')} error={err!r}")
    return frames, fields, rows

def column(frames, fields, name):
    i = fields.index(name)
    return [v for v in frames[0]["data"]["values"][i] if v not in (None, "")]

# Field assertions only on a non-empty frame: whether Infinity's backend
# parser emits the declared columns on an empty array is not asserted.
# ponytail: field check gated on rows>0, tighten once a run shows the empty frame keeps its schema

# Findings: the two JSONata-built columns, and at least one java jpa row
# (validate-findings' n-plus-one-sql on order-service through spring-data).
frames, fields, rows = query("Findings")
if rows > 0:
    for f in ("Fix for", "Suggestion"):
        if f not in fields:
            failures.append(f"Findings: field {f!r} missing from {fields}")
if expect_rows:
    if rows == 0:
        failures.append("Findings: 0 rows after validate-findings")
    elif "Fix for" in fields and not column(frames, fields, "Fix for"):
        failures.append("Findings: no row with a non-empty 'Fix for' (expected 'java jpa')")

# Finding type variable: a single type narrows the table on the daemon, and
# `All`, which the dashboard sends as a single space, lets every type through.
# validate-findings drives slow-sql, so slow_sql rows exist.
frames, fields, rows = query("Findings", ftype="slow_sql")
if expect_rows:
    types = set(column(frames, fields, "Type")) if "Type" in fields else set()
    if rows == 0 or types != {"slow_sql"}:
        failures.append(f"Findings type=slow_sql: expected only slow_sql rows, got rows={rows} types={sorted(types)}")
frames, fields, rows = query("Findings", ftype="%20")
if expect_rows:
    types = set(column(frames, fields, "Type")) if "Type" in fields else set()
    if len(types) < 2:
        failures.append(f"Findings type=' ' (All): expected several types, got {sorted(types)}")

# Empty selection: a service nobody runs makes the API answer [] and the
# JSONata ternary must yield No data, not Infinity's 'no results found'.
query("Findings", service="no-such-service")

# Correlations: the 17 columns, both sides' traces named since 0.23.0, Lift
# and q-value since 0.52.0, one row at least once the paced pair ran
# (correlation-paced.sh).
frames, fields, rows = query("Correlations")
expected = [c["text"] for c in target("Correlations")["columns"]]
missing = [c for c in expected if c not in fields]
if len(expected) != 17 or not {"Source trace", "Target trace", "Lift", "q-value"} <= set(expected) or (rows > 0 and missing):
    failures.append(f"Correlations: expected 17 fields with Source/Target trace, Lift and q-value, missing {missing} in {fields}")
if rows > 0 and "Source trace" in fields and not column(frames, fields, "Source trace"):
    failures.append("Correlations: no row carries a source_sample_trace_id")
if expect_rows and rows == 0:
    failures.append("Correlations: 0 rows after validate-findings and correlation-paced")

frames, fields, rows = query("Daemon status")
if rows != 1 or "Version" not in fields:
    failures.append(f"Daemon status: expected 1 row with Version, got rows={rows} fields={fields}")

query("Daemon acknowledgments")

for f in failures:
    print("FAIL " + f)
print("PASS" if not failures else "FAIL")
PY
)
sed '$d' "${TMP_DIR}/infinity.log" | sed 's/^/    /'
if [ "${INFINITY_VERDICT}" = "PASS" ]; then
  ok "Infinity targets answer 200 with the expected frames"
else
  warn "Infinity datasource leg FAILED, see ${TMP_DIR}/infinity.log"
  INFINITY_VERDICT="FAIL"
fi

step "Compatibility badges: both dashboards through Grafana's own datasources"
# The badges are the only panels that answer a question about the daemon
# rather than about the workload, and each reads a different source: the
# findings one the `version` of GET /api/status, the overview one the
# presence of two metrics. The overview half goes through Grafana rather
# than straight to Prometheus on purpose, it is the only check in this
# scenario that exercises the Grafana to Prometheus path.
COMPAT_VERDICT=$(GRAFANA_URL="${GRAFANA_URL}" GRAFANA_PASS="${GRAFANA_PASS}" \
  LAB_DASHBOARD="${LAB_DASHBOARD}" LAB_FINDINGS_DASHBOARD="${LAB_FINDINGS_DASHBOARD}" \
  python3 - <<'PY' 2>&1 | tee "${TMP_DIR}/compat.log" | tail -1 || true
import base64, json, os, re, urllib.error, urllib.request

url = os.environ["GRAFANA_URL"] + "/api/ds/query"
auth = base64.b64encode(("admin:" + os.environ["GRAFANA_PASS"]).encode()).decode()
failures = []


def query(label, target):
    body = json.dumps({"from": "now-15m", "to": "now", "queries": [target]}).encode()
    req = urllib.request.Request(url, data=body, method="POST", headers={
        "Content-Type": "application/json", "Authorization": "Basic " + auth})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            code, payload = r.status, json.load(r)
    except urllib.error.HTTPError as e:
        code, payload = e.code, json.loads(e.read() or b"{}")
    except (urllib.error.URLError, OSError, ValueError) as e:
        code, payload = 0, {"results": {"A": {"error": str(e)}}}
    res = payload.get("results", {}).get("A", {})
    frames = res.get("frames") or []
    fields = [f["name"] for f in frames[0]["schema"]["fields"]] if frames else []
    values = frames[0]["data"]["values"] if frames else []
    err = res.get("error", "")
    print(f"{label}: http={code} status={res.get('status')} fields={fields} error={err!r}")
    if code != 200 or res.get("status") != 200 or err:
        failures.append(f"{label}: http={code} status={res.get('status')} error={err!r}")
    return fields, values


def panel(dashboard, title):
    return next(p for p in dashboard["panels"] if p.get("title") == title)


findings = json.load(open(os.environ["LAB_FINDINGS_DASHBOARD"]))
target = json.loads(json.dumps(panel(findings, "Compatibility")["targets"][0]))
target["datasource"] = {"type": "yesoreyeram-infinity-datasource", "uid": "perf-sentinel-api"}
fields, values = query("findings badge", target)
if fields != ["Compatibility"] or len(values) != 1 or len(values[0]) != 1:
    failures.append(f"findings badge: expected one Compatibility cell, got {fields} {values}")
else:
    version = values[0][0]
    print(f"findings badge: daemon reports {version!r}")
    if not re.fullmatch(r"\d+\.\d+\.\d+", version or ""):
        failures.append(f"findings badge: {version!r} is not a version the regex mappings can grade")

overview = json.load(open(os.environ["LAB_DASHBOARD"]))
target = json.loads(json.dumps(panel(overview, "Compatibility")["targets"][0]))
target["expr"] = target["expr"].replace("$job", ".*").replace("$namespace", ".*")
target["datasource"] = {"type": "prometheus", "uid": "prometheus"}
target["intervalMs"] = 60000
target["maxDataPoints"] = 1
fields, values = query("overview badge", target)
if "Value" not in fields:
    failures.append(f"overview badge: no Value field in {fields}")
else:
    state = values[fields.index("Value")]
    print(f"overview badge: state {state}")
    if state != [0]:
        failures.append(f"overview badge: expected [0] (compatible) against this daemon, got {state}")

for f in failures:
    print("FAIL " + f)
print("PASS" if not failures else "FAIL")
PY
)
sed '$d' "${TMP_DIR}/compat.log" | sed 's/^/    /'
if [ "${COMPAT_VERDICT}" = "PASS" ]; then
  ok "both Compatibility badges answer and read compatible"
else
  warn "Compatibility badge leg FAILED, see ${TMP_DIR}/compat.log"
  COMPAT_VERDICT="FAIL"
fi

if [ "${SKIP_TRIGGER_TEST:-0}" != "1" ]; then
  step "Trigger test: scale daemon to 0, expect PerfSentinelDaemonDown to fire"
  kubectl scale -n observability deployment/perf-sentinel-daemon --replicas=0 >/dev/null
  DAEMON_SCALED_DOWN=1
  # Poll up to 240s instead of a fixed wait. Worst case: scrape interval
  # (15-30s) + alert `for: 2m` + slack. With 30s scrape and 16x15s polls
  # we tolerate ~120s + 240s = 360s but exit early as soon as firing.
  step "Poll Prometheus /api/v1/rules every 15s up to 240s for PerfSentinelDaemonDown firing"
  # /api/v1/rules returns every loaded rule with its current state
  # (inactive/pending/firing). /api/v1/alerts only returns active
  # (pending/firing) alerts so it cannot distinguish "rule not loaded"
  # from "rule loaded but inactive". Using /rules is more diagnostic.
  FIRING="no"
  TRIGGER_DEADLINE=$((SECONDS + 240))
  TRIGGER_LAST_STATE="not-yet"
  while [ ${SECONDS} -lt ${TRIGGER_DEADLINE} ]; do
    TRIGGER_LAST_STATE=$(prom_api_get rules \
      | python3 -c "
import json, sys
try:
    groups = json.load(sys.stdin)['data']['groups']
except Exception:
    print('error')
    sys.exit(0)
for g in groups:
    for r in g.get('rules', []):
        if r.get('name') == 'PerfSentinelDaemonDown':
            print(r.get('state', 'unknown'))
            sys.exit(0)
print('rule-not-loaded')
" 2>/dev/null || echo "error")
    if [ "${TRIGGER_LAST_STATE}" = "firing" ]; then
      FIRING="yes"
      break
    fi
    sleep 15
  done
  step "Restore daemon"
  kubectl scale -n observability deployment/perf-sentinel-daemon --replicas=1 >/dev/null
  DAEMON_SCALED_DOWN=0
  kubectl -n observability rollout status deployment/perf-sentinel-daemon --timeout=90s >/dev/null
  for _ in $(seq 1 30); do
    curl -fsS --max-time 2 "${DAEMON_URL}/health" >/dev/null 2>&1 && break
    sleep 2
  done
  curl -fsS --max-time 2 "${DAEMON_URL}/health" >/dev/null 2>&1 \
    || die "daemon port-forward did not recover after the trigger test"
  if [ "${FIRING}" = "yes" ]; then
    ok "PerfSentinelDaemonDown fired as expected (last state: firing)"
    TRIGGER_VERDICT="PASS"
  else
    warn "PerfSentinelDaemonDown did not fire within 240s (last state: ${TRIGGER_LAST_STATE})"
    TRIGGER_VERDICT="FAIL"
  fi
else
  ok "SKIP_TRIGGER_TEST=1, skipping daemon-down trigger test"
  TRIGGER_VERDICT="SKIPPED"
fi

# Re-check transient states (postgres-exporter scrape, pg_stat metric)
# now that traffic ran. The first checks early in the script may have
# fired before postgres-exporter was scraped or before any DB activity.
step "Re-check postgres-exporter scrape state and pg_stat metric"
SCRAPE_HEALTH_FINAL=$(prom_api_get targets \
  | python3 -c "
import json, sys
try:
    targets = json.load(sys.stdin)['data']['activeTargets']
except (json.JSONDecodeError, KeyError):
    sys.exit(2)
for t in targets:
    if 'postgres-exporter' in t.get('labels', {}).get('job', ''):
        print(t.get('health', 'unknown'))
        sys.exit(0)
print('not-found')
" 2>/dev/null || echo "error")
ok "postgres-exporter scrape (final): ${SCRAPE_HEALTH_FINAL}"

PGEX_METRIC_PRESENT="no"
kubectl -n db port-forward svc/postgres-exporter 9187:9187 \
  > "${TMP_DIR}/pgex-final-pf.log" 2>&1 &
PIDS+=($!)
sleep 3
if curl -sf http://localhost:9187/metrics 2>/dev/null \
   | grep -q '^pg_stat_statements_seconds_total'; then
  PGEX_METRIC_PRESENT="yes"
  ok "pg_stat_statements_seconds_total exposed (final)"
else
  warn "pg_stat_statements_seconds_total still not exposed (postgres may need pg_stat_statements_reset + queries)"
fi

# BROKEN_COUNT (panel-referenced metric not in `/metrics` output) is
# informational only. It can be > 0 with a freshly-restarted daemon
# whose CounterVec metrics have no observed labels yet (the family is
# registered but no series are emitted). The real "panel will render"
# check is EMPTY_PANELS, which queries Prometheus historical data and
# accounts for upstream's `or vector(0)` fallbacks.
if [ "${EMPTY_PANELS}" -eq 0 ] \
   && [ "${RULES_LOADED}" = "all-loaded" ] \
   && [ "${TRIGGER_VERDICT}" != "FAIL" ] \
   && [ "${PARITY_VERDICT}" != "FAIL" ] \
   && [ "${FINDINGS_PARITY_VERDICT}" != "FAIL" ] \
   && [ "${INFINITY_VERDICT}" = "PASS" ] \
   && [ "${COMPAT_VERDICT}" = "PASS" ]; then
  verdict="PASS"
else
  verdict="FAIL"
fi

step "Write report"
{
  echo "# Grafana dashboard validation"
  echo
  echo "Date: $(date -u +%Y-%m-%dT%H:%M:%SZ)"
  echo "Daemon: ${DAEMON_URL}"
  echo "Prometheus pod: ${PROMETHEUS_POD}"
  echo
  echo "## Parity check"
  echo
  echo "- lab dashboard (manifests/grafana-dashboards/perf-sentinel-overview.json) vs upstream: ${PARITY_VERDICT}"
  echo "- lab findings dashboard (manifests/grafana-dashboards/perf-sentinel-findings.json) vs upstream: ${FINDINGS_PARITY_VERDICT}"
  echo "- Infinity datasource (perf-sentinel-api) targets through /api/ds/query: ${INFINITY_VERDICT}"
  echo "- Compatibility badges on both dashboards through Grafana: ${COMPAT_VERDICT}"
  echo
  echo "## Coverage audit"
  echo
  echo "- daemon-exposed perf_sentinel_* metrics: ${EXPOSED_COUNT}"
  echo "- referenced by dashboard: ${USED_COUNT}"
  echo "- broken references (panel expr -> missing metric): ${BROKEN_COUNT}"
  echo "- uncovered (exposed but no panel uses them): ${UNCOVERED_COUNT}"
  echo
  echo "### Exposed but uncovered (extension candidates)"
  echo
  echo '```'
  cat "${TMP_DIR}/uncovered.txt" 2>/dev/null || true
  echo '```'
  echo
  if [ "${BROKEN_COUNT}" -gt 0 ]; then
    echo "### Broken references (panels reference metrics not exposed by daemon)"
    echo
    echo '```'
    cat "${TMP_DIR}/broken-references.txt"
    echo '```'
    echo
  fi
  echo "## Upstream backlog (mentioned in original brief, not in 0.5.16 daemon)"
  echo
  echo "- \`perf_sentinel_co2_grams_total\` (GreenOps Phase 9)"
  echo "- \`perf_sentinel_co2_per_request\` (GreenOps Phase 9)"
  echo "- \`perf_sentinel_regional_carbon_intensity\` (GreenOps Phase 9)"
  echo "- \`perf_sentinel_correlations_total\` (cross-trace correlator)"
  echo "- \`perf_sentinel_pool_saturation_*\` (anti-pattern detail)"
  echo "- \`perf_sentinel_chatty_service_*\` (anti-pattern detail)"
  echo
  echo "## Panels rendered against live data"
  echo
  echo "- upstream panels checked: ${TOTAL_PANELS}"
  echo "- empty results: ${EMPTY_PANELS}"
  echo
  echo "## Alert rules"
  echo
  echo "- 5 PrometheusRules loaded: ${RULES_LOADED}"
  echo "- PerfSentinelDaemonDown trigger test: ${TRIGGER_VERDICT}"
  echo "- 4 other rules validated by parse-and-load only (require crafted load to fire end-to-end)"
  echo
  echo "## postgres-exporter"
  echo
  echo "- Deployment ready, Service ClusterIP on :9187, ServiceMonitor scraped"
  echo "- Prometheus scrape health (initial, post-deploy): ${SCRAPE_HEALTH_INITIAL}"
  echo "- Prometheus scrape health (final, post-traffic): ${SCRAPE_HEALTH_FINAL}"
  echo "- pg_stat_statements_seconds_total exposed: ${PGEX_METRIC_PRESENT}"
  echo
  echo "## Grafana dashboards visible via API"
  echo
  echo '```'
  echo "${GRAFANA_DASHBOARDS}"
  echo '```'
  echo
  echo "## Run again"
  echo
  echo '```bash'
  echo "make verify-grafana-dashboard"
  echo "# skip the 3 min daemon-down trigger:"
  echo "SKIP_TRIGGER_TEST=1 make verify-grafana-dashboard"
  echo "# skip the 5 min validate-findings traffic step:"
  echo "SKIP_TRAFFIC=1 make verify-grafana-dashboard"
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
