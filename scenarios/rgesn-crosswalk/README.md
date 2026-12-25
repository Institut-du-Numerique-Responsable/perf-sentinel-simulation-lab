# `rgesn-crosswalk` scenario

Locks the **0.8.13 gate G2**: the RGESN 2024 crosswalk surfaced on
`applications[].anti_patterns[].rgesn_criteria` in an internal disclosure
(`--confidentiality internal` = per-anti-pattern detail).

Asserts the exact detector → RGESN criteria mapping:

| detector                              | RGESN                         |
|---------------------------------------|-------------------------------|
| `n_plus_one_sql`, `n_plus_one_http`   | `7.1`, `6.1`                  |
| `redundant_sql`, `redundant_http`     | `7.1`, `6.5`                  |
| `chatty_service`                      | `4.9`, `6.1`                  |
| `excessive_fanout`, `pool_saturation` | `3.2`                         |
| `slow_sql`, `slow_http`               | *field omitted from the wire* |
| `serialized_calls` (since 0.58.1)     | *field omitted from the wire* |

Hermetic: `analyze` the committed multi-pattern fixture
`artifacts/fixtures/em-real-time-traces.json` (yields `n_plus_one_sql`,
`n_plus_one_http`, `redundant_sql/http`, `chatty_service`, `excessive_fanout`,
`serialized_calls`, `slow_http`), wrap the report as one archived window, then
`disclose --intent internal`. Reuses the committed disclose org-config.

## Run

```
make verify-rgesn-crosswalk
PERF_SENTINEL_VERSION=0.8.13-rc make verify-rgesn-crosswalk   # pre-release
```

## Which binary this runs against

`scripts/resolve-image.sh` picks the image: `PERF_SENTINEL_IMAGE` (a full
reference, for a locally built pre-release), then `PERF_SENTINEL_VERSION` (a
GHCR tag), then the pin in `manifests/perf-sentinel-daemon.yaml`.

It used to default to a hardcoded old tag, so the scenario ran green on
every release without ever touching the version under validation. The
gate reported a PASS for code it had not executed. The 0.9.25 round is
what surfaced that, and every image-based scenario now shares
this resolution.
