# cross-trace correlation finding

## Use case

A system has many services calling each other. The daemon's rolling
window correlator tracks span templates that systematically co-occur
across traces. When `service-A.span-X` consistently leads to
`service-B.span-Y` within the configured lag window, the correlator
exposes the pair via `/api/correlations` with a confidence score.
Operators use this to spot tight cross-service coupling, surface
latency sources, or detect cascade-prone request chains.

## Run

```bash
make verify-correlation-finding
```

## What is verified

The verify script runs `make validate-findings` (the 12 anti-pattern
bursts), then `scripts/correlation-paced.sh` (25 order-service N+1
messaging requests 6 s apart, `scenarios/correlation-paced.js`), waits
45 s for the last traces to close, and queries `/api/correlations` on the
lab daemon. PASS when:

- at least one entry is published, every entry carries `q_value` <= 0.05
  and `approximate` false;
- the order-service `n_plus_one_messaging` -> notification-service
  `n_plus_one_sql` pair (the RabbitMQ publish and its consumer) is among
  them;
- every entry carries `grouping_key`/`grouping_value`, stays within one
  grouping and has no legacy `namespace` field.

Since 0.52.0 a pair is published only when its stratified coincidence
test passes (q <= `fdr_alpha`, 0.05). The dense validate-findings bursts
co-occur by chance as much as by coupling and publish nothing on their
own; the paced requests leave the gaps the test needs. On 0.52.0 the
pair reads K 25 of 25 sources against about 16 expected, q 2e-5 to
4e-5, median lag 2 ms to 1.6 s.

## Configuration

Daemon `config.toml`:

```toml
[daemon.correlation]
enabled = true
window_minutes = 5
lag_threshold_ms = 5000
min_co_occurrences = 2
```

Set in `manifests/perf-sentinel-daemon.yaml` for the lab. A lag above
15000 marks every pair `approximate` on 0.52.0, and `min_confidence` is
deprecated there.

## Output

`/tmp/scenario-correlation-finding-report.md` plus the raw
correlation list at `/tmp/correlation-finding/correlations.json`.
