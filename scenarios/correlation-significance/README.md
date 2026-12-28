# correlation-significance

The 0.52.0 cross-trace correlator publishes a pair only when a stratified
event-coincidence test says the pair beats chance.

## Why it exists

Until 0.51 a pair was published once it reached `min_co_occurrences` and its
trigger rate reached `min_confidence` (default 0.7). Two streams that share a
traffic peak pass that gate without any coupling. 0.52.0 compares each
candidate's count K with the count E[K] expected under independence inside
30 s strata, adjusts the p-values over the family (`fdr_method`, `bh` or
`by`) and publishes q <= `fdr_alpha` (default 0.05). A burst of sources less
than `lag_threshold_ms` apart counts once. `min_confidence` is deprecated,
default 0.

`correlation-event-time` and `correlation-finding` only ask that some pair
exists, which a count gate satisfies too.

## Run

```bash
make verify-correlation-significance
```

Needs the local release binary, python3 with the packages of
`tools/tracegen/requirements.txt`, and curl. No cluster, no Docker. Set
`PERF_SENTINEL_LOCAL_BIN` to run it against another build.

## What is verified

`send_corpus.py` sends each corpus in one OTLP request. The daemon sorts a
batch's findings by trace id before the correlator reads them, and the trace
ids follow event time (except Q6), so every count is exact. Lag 2 s, window
10 min.

| Leg | Check |
| --- | --- |
| Q1 | A, then B 500 ms later, in 16 slots: published with `q_value` <= 0.05, `lift` > 1, `approximate` false, lift = K / E[K] |
| Q2 | E and F independent, 75% of each inside the same 60 s: neither direction published |
| Q3 | C repeats each source 4 times 300 ms apart: C -> D has K 16 over 16 sources from 64 C findings, as A -> B |
| Q4 | `/api/config` shows `correlation_fdr_alpha` 0.05 and `correlation_fdr_method` `bh` by default, 0.1 and `by` when set |
| Q5 | `min_confidence` in the TOML logs the deprecation and the daemon starts; a 20 s lag and a 90 min window are warned about |
| Q6 | Trace ids in reverse event-time order: C -> D and A -> B still count 16; G, one per second for 12 s in 8 strata, counts 48 sources out of 96 findings |

Q2 writes `min_confidence = 0`, the 0.52 default, so a 0.51 build drops its
0.7 floor too and only the q-value gate tells the builds apart.

## Control

On 0.51.1 every leg fails: no statistics on Q1, E -> F and F -> E published
with K 13 and 15 on Q2, K 64 on Q3, no FDR keys in `/api/config`, and the
`fdr_alpha` key refused at config load on Q5.

On 0.58.2 only Q6 fails: the correlator compared a finding with the latest
counted source only, so C -> D counts 61 sources and G -> H 95.

## Output

`/tmp/scenario-correlation-significance-report.md`, plus the corpora, the
correlations and the daemon logs under `/tmp/correlation-significance/`.
