#!/usr/bin/env python3
"""Send one correlation corpus in a single OTLP request, every trace placed
in event time, and print the corpus as JSON.

The daemon sorts a batch's findings by trace id before the correlator sees
them, so trace ids follow event time here, except for the unordered corpus,
whose ids run against it.

Corpora (event times relative to --anchor-ms, which sits on a 30 s stratum
boundary):
  coupled  16 slots 15 s apart. A at 1 s + jitter, B 500 ms after it: a
           coupling. C as a burst of 4 occurrences 300 ms apart at 7 s +
           jitter, D 1 s after the burst's first: the same coupling, each
           source repeated. A and B never come within 2 s of C or D.
  spike    E and F independent, 8 strata of 30 s. One E and one F per
           stratum at uniform times, plus 10 of each in strata 3 and 4: a
           shared traffic peak and no coupling.
  unordered  the coupled corpus plus a steady flow, trace ids in reverse
           event time order. G one per second for 12 s at the start of each
           of 8 strata, H 500 ms after each.
"""

import argparse
import json
import os
import random
import sys

LAB_ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(LAB_ROOT, "tools", "tracegen"))
import templates  # noqa: E402
from emit_at import build  # noqa: E402
from tracegen import HttpPbSender, to_otlp_request  # noqa: E402

STRATUM_MS = 30_000


def coupled(rng):
    events = []
    for k in range(16):
        slot = k * 15_000
        a = slot + 1_000 + rng.randrange(1_500)
        events += [("csig-a", "orders", a), ("csig-b", "payments", a + 500)]
        c0 = slot + 7_000 + rng.randrange(1_500)
        events += [("csig-c", "carts", c0 + i * 300) for i in range(4)]
        events.append(("csig-d", "stock", c0 + 1_000))
    return events


def spike(rng):
    events = []
    for s in range(8):
        n = 11 if s in (3, 4) else 1
        for service, table in (("csig-e", "users"), ("csig-f", "invoices")):
            events += [(service, table, s * STRATUM_MS + rng.uniform(500, 29_500)) for _ in range(n)]
    return [(svc, tbl, int(t)) for svc, tbl, t in events]


def unordered(rng):
    # The 7 ms keeps the flow off the milliseconds of the coupled events.
    events = coupled(rng)
    for s in range(8):
        for i in range(12):
            g = s * STRATUM_MS + 1_007 + i * 1_000
            events += [("csig-g", "audits", g), ("csig-h", "ledgers", g + 500)]
    return events


def main():
    p = argparse.ArgumentParser()
    p.add_argument("--endpoint", required=True)
    p.add_argument("--corpus", choices=["coupled", "spike", "unordered"], required=True)
    p.add_argument("--anchor-ms", type=int, required=True)
    p.add_argument("--seed", type=int, default=52)
    p.add_argument("--trace-base", type=int, default=0x5100)
    a = p.parse_args()
    rng = random.Random(a.seed)
    corpora = {"coupled": coupled, "spike": spike, "unordered": unordered}
    events = sorted(corpora[a.corpus](rng), key=lambda e: e[2])
    if len({t for _, _, t in events}) != len(events):
        sys.exit("two events share a millisecond, the source side would follow arrival order")
    batch = []
    for i, (service, table, rel_ms) in enumerate(events):
        at_ms = a.anchor_ms + rel_ms
        num = a.trace_base + (len(events) - 1 - i if a.corpus == "unordered" else i)
        batch.append((num, service, build("n_plus_one", at_ms * templates.MS, table, num)))
    HttpPbSender(a.endpoint).send_raw(to_otlp_request(batch, 0, ()).SerializeToString())
    json.dump([{"service": s, "rel_ms": t} for s, _, t in events], sys.stdout)


if __name__ == "__main__":
    main()
