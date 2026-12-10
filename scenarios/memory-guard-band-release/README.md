# memory-guard-band-release

The `[daemon] memory_high_water_pct` guard of perf-sentinel 0.42.1, read from a
real cgroup v2 limit on a throwaway container of the image under test.

## Why it exists

On a production daemon with an 85% mark on a 1 GiB limit, the working set parked
at 80.7%, above the 80% resume point, and every span was refused for 16 hours
until a rollout restarted the pod. 0.42.1 clears the flag after 60 seconds inside
the hysteresis band, or one `trace_ttl_ms` when that is longer. The engine's unit
tests feed the state machine ratios by hand, so nothing else exercises the path
from `memory.current` and `memory.max` to the gauge and the 503.

`docker update --memory` moves `memory.max` live, which places the ratio above
the mark, inside the band or below it on demand, with no load generator. The
mark is 85, so the band runs from 80 to 85.

## What it asserts

| id | assertion |
|----|-----------|
| I1 | below the mark the gauge reads 0 and an OTLP export answers 200 |
| C1 | above the mark the gauge reads 1 within 5 seconds |
| C2 | an OTLP export answers 503 |
| C3 | `perf_sentinel_otlp_rejected_total{reason="memory_pressure"}` grew by 1 |
| P1 | a ratio parked above the mark stays rejected for 75 seconds, with no release warning |
| B1 | a ratio parked inside the band releases after 55 to 75 seconds |
| B2 | the warning `memory working set held at` fires once and names a ratio inside the band |
| B3 | an OTLP export answers 200 again |
| R1 | crossing the mark again sets the gauge |
| R2 | falling below the resume mark clears the gauge within 5 seconds |
| R3 | that recovery logs no release warning |
| O1 | a ratio alternating between 87% and 83% every 5 seconds still releases |
| T1 | with `trace_ttl_ms = 90000` the hold lasts 85 to 105 seconds |
| T2 | the warning of that release names `90s` |

The working set of an idle daemon is about 7 MiB, so one 2 MiB allocator step
moves the ratio by some 25 points, across the whole 5-point band, and the guard
then rightly keeps rejecting or resumes below the band. B and T held only when
the working set happened to be larger, so they failed on a sound daemon: 0.52.1
and 0.53.0 both missed T1 on 2026-12-10, and 0.53.0 missed B1 too. Each daemon
is therefore warmed up first: 2,000 N+1 traces on distinct tables, whose
findings and masked spans stay resident (`max_retained_traces = 2000`), bring
the working set to about 110 MiB, where one allocator step moves the ratio under
2 points. The script waits for those findings, then for seven working-set
readings 5 seconds apart, each within 2 MiB of the one before (the set takes a
second step down about 30 seconds after the findings land), before it places
any ratio. It still re-pins the ratio every 5 seconds during a hold, since
the warmed set drifts down by a few MiB over minutes.

Against 0.42.0 the export still answers 503 after 91 seconds in the band, and
B1, B2, B3, O1, T1 and T2 fail, observed on 2026-11-05.

## Not in the release gate

`make verify-all-scenarios` leaves this scenario out, and
`scripts/check-scenario-count.py` lists it as excluded with the reason: even
warmed, the working set of the `trace_ttl_ms = 90000` daemon steps by 5 to 8 MiB
every 30 to 60 seconds for minutes, so the T leg cannot hold a 5-point band. On
2026-12-10 the warmed version passed the I, C, P, B, R and O legs in four runs
out of four and the T leg in one out of four. Run it by hand, and read a T
failure against that.

## Prerequisites

- Docker with cgroup v2, `curl`, `python3`.
- Port 15441 free on loopback (`PORT` overrides it).
- The image resolves through `scripts/resolve-image.sh`.

## Run

```bash
make verify-memory-guard-band-release
# or
./scenarios/memory-guard-band-release/verify.sh
```

About 13 minutes. Report: `/tmp/scenario-memory-guard-band-release-report.md`.
