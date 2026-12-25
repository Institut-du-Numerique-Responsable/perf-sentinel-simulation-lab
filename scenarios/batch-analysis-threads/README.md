# batch-analysis-threads

The batch commands analyze on one thread per core since 0.56.0. This scenario
checks that the thread count never shows in the report, and that a run under
`--memory-limit-mib` stays on one thread.

## Why it exists

Every analysis thread takes its stack and heap out of the memory cap. Before
the one-thread default, one thread per core could not start under a low cap on
a many-core host: the run stopped on `ThreadPoolBuildError` where 0.55.0
completed.

## What it asserts

| id | assertion |
|----|-----------|
| T1 | `analyze` prints the same JSON and SARIF on 1, 8 and the default threads |
| T2 | they equal those of 0.55.0, the last single-threaded release (version, duration and, since 0.58.0, carbon bounds masked) |
| T3 | under the cap, the default completes with the same report |
| T4 | under the cap, `RAYON_NUM_THREADS=0` behaves as unset |
| T5 | under the cap, 32 threads abort, so the cap bites |

T3 and T4 only catch a lost default on a host with 12 cores or more: with
fewer, one thread per core fits under the default cap too. The abort of T5
shows as exit 139 rather than 134, because the engine is PID 1 in its
container and cannot raise SIGABRT on itself.

## Run

```bash
make verify-batch-analysis-threads

# Against a locally built pre-release image:
PERF_SENTINEL_IMAGE=perf-sentinel:0.56.0-<sha> make verify-batch-analysis-threads
```
