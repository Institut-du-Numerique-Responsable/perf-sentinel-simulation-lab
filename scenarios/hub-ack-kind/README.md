# hub-ack-kind

**Claim.** The acknowledgment kind of perf-sentinel 0.52.0 (`false_positive`, `intentional`,
`other`) crosses PerfSentinelHub 0.27.0 in both directions without being dropped, rewritten or
invented. An ack the daemon takes with a kind is mirrored and listed with it on
`GET /api/sources/{id}/acks`. An ack posted through the Hub's relay with a kind reaches the
daemon typed. A kind the Hub does not know is refused with a 400 before the daemon sees it. And
`GET /api/detectors/precision` counts the acked findings by kind, hiding its shares while fewer
than 5 acks are typed.

## Why it exists

`ack-kind` proves the kind on the daemon alone, and the Hub's tests prove the mirror, the relay
and the precision count against a fake daemon. Neither sees the other. The precision figure is
derived from the kinds, so a kind lost between the daemon and the Hub skews it without any error.

## Setup

An isolated daemon and Hub in the scenario's own namespace, from the images the shared pair
runs (seed them with `make seed-daemon-local` and `make seed-hub-local` from the two branches
under test):

- the daemon runs `[daemon.ack]` on an `emptyDir`, with the lab's read key and a
  scenario-generated ack key, never stored;
- the Hub polls it every 5 s with the read key, holds the ack key as the source's ack
  credential (`AckHeaderName/Value`), and trusts the proxy identity header for the relay
  (`Hub:AckRelay:TrustIdentityHeader`), as `hub-recap` and `hub-card` do.

Three N+1 SQL findings are sent with `tools/tracegen/emit_at.py`, one per service, since no
shop endpoint reaches an isolated daemon. The pre-flight refuses a Hub that does not answer 200
on `GET /api/detectors/precision` or does not report `ack_relay` for the source, since either
would fail a later leg for the wrong reason. It also needs the Python packages of
`tools/tracegen/requirements.txt`.

## Verdicts

| Sub-test | Passes when |
| --- | --- |
| three findings reach the Hub | the Hub's `/api/findings` holds the three N+1 findings of the source |
| a daemon ack is mirrored with its kind | an ack posted to the daemon with `kind: false_positive` is listed with that kind on the Hub's `GET /api/sources/{id}/acks` |
| the Hub relays the kind to the daemon | `POST /api/sources/{id}/acks` with `kind: intentional` answers 204, the daemon's `GET /api/acks` lists it as `intentional` by the caller, and the Hub's mirror follows at once |
| an unknown kind is refused before the daemon | `kind: wontfix` answers 400 and the daemon's `GET /api/acks` holds no ack of that finding |
| precision counts by kind, shares hidden under 5 | `n_plus_one_sql` reads 3 findings, 2 acked, 1 `false_positive`, 1 `intentional`, `shown: false` and every share and bound `null`, one source counted and none skipped |

The report lands in `/tmp/scenario-hub-ack-kind-report.md`. `KEEP_NAMESPACE=yes` keeps the
isolated pair for inspection. On a Hub before 0.27.0 the pre-flight stops: it has no precision
route.
