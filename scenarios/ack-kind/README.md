# ack-kind

The 0.52.0 acknowledgment kind, from the CLI and the API to the daemon JSONL,
the CI TOML baseline and the listings.

## Why it exists

An acknowledgment gets an optional `kind`: `false_positive` (the detector is
wrong), `intentional` (the pattern is real and kept) or `other`, with the CLI
spelling `false-positive` accepted. The Hub will derive a detector precision
from it, so a kind that is silently dropped, rewritten or invented on the way
skews that figure without any error.

## Run

```bash
make verify-ack-kind
```

Needs the local release binary, python3 and curl. No cluster, no Docker. Set
`PERF_SENTINEL_LOCAL_BIN` to run it against another build.

## What is verified

One daemon starts on a JSONL holding a line written before kinds existed, and
on a TOML baseline with one entry per spelling and one without.

| Leg | Check |
| --- | --- |
| K1 | `ack create --kind false-positive`: `/api/acks` lists `false_positive`, `ack list` shows it under KIND and `-` for the old line, the JSONL holds it |
| K2 | `--kind bogus` exits 2 and names the accepted values; a raw POST with `"kind":"wontfix"` answers 422 and names them; nothing is stored |
| K3 | the old line loads untyped before and after a restart, compaction adds no `kind` key, the typed ack keeps its kind |
| K4 | `/api/acks?include_toml=true`: daemon rows `false_positive` and untyped, TOML rows `intentional`, `false-positive` read as `false_positive`, and untyped |

## Control

On 0.51.1 every leg fails but K3, the compatibility leg, which passes on both.

## Output

`/tmp/scenario-ack-kind-report.md`, plus the listings, the JSONL and the daemon
log under `/tmp/ack-kind/`.
