# grid-intensity-2025

0.52.1 refreshes the national rows of the embedded grid-intensity table from
Ember's 2025 release, after `refresh-datasets` moved to Ember's new yearly
generation file.

## What it asserts

`analyze --format json` over one N+1 trace stamped 14:32 UTC, with each
region as `[green] default_region`, reading `green_summary.regions[0]`:

| id | region | hourly profiles | expected |
|----|--------|-----------------|----------|
| G1 | `be` | off | 151.3, `annual` |
| G2 | `europe-west1` | off | 151.3, `annual` |
| G3 | `europe-west1` | on | 146.0, `hourly` (the renormalized 14:00 UTC value) |
| G4 | `au` | off | 518.0, `annual` |
| G5 | `ap-southeast-2` | on | 538.7, `hourly` |

With `PERF_SENTINEL_CONTROL_BIN` set, the same legs run on an older binary
and must all fail.

## Run

```bash
cd ~/RustroverProjects/perf-sentinel && cargo build --release -p perf-sentinel
make verify-grid-intensity-2025
PERF_SENTINEL_CONTROL_BIN=/path/to/perf-sentinel-0.52.0 make verify-grid-intensity-2025
```

Local release binary, jq, awk. No cluster, a few seconds. Report at
`/tmp/scenario-grid-intensity-2025-report.md`.

## What it found (2026-12-09)

On 0.52.1, PASS on all five legs. Control on the published 0.52.0
macOS arm64 binary: every leg fails (109.3, 109.3, 105.5, 524.6, 568.0).
