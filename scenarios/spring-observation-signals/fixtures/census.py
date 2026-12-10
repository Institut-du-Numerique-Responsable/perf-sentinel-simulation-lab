"""Census helpers for spring-observation-signals/verify.sh.

  census.py findings <analyze.json | /api/findings.json>
      One line per finding:
      `<type>\t<service>\t<source_endpoint>\t<template>\t<occurrences>\t<distinct_params>\t<window_ms>\t<fix framework or ->\t<signature>`.
  census.py shape <otlp.ndjson>
      One line per span shape the scenario relies on, `<label>\t<count>`:
      CLIENT spans tagged `uri` with a template variable and no `url.template`,
      PRODUCER and CONSUMER spans without `messaging.system`, by first word of
      their Spring key (`pulsar`, `rabbit`, `jms`, `integration`).
"""
import collections
import json
import sys


def findings(path):
    doc = json.load(open(path))
    rows = doc["findings"] if isinstance(doc, dict) else doc
    for f in rows:
        f = f.get("finding", f)
        p = f["pattern"]
        fix = (f.get("suggested_fix") or {}).get("framework", "-")
        print("\t".join(str(x) for x in (
            f["type"], f["service"], f["source_endpoint"], p["template"],
            p["occurrences"], p.get("distinct_params", "-"), p.get("window_ms", "-"), fix, f["signature"])))


def spring_family(attrs):
    for key in attrs:
        if key.startswith("spring.pulsar."):
            return "pulsar"
        if key.startswith("spring.rabbit.") or attrs.get("peer.service") == "RabbitMQ":
            return "rabbit"
        if key.startswith("spring.integration."):
            return "integration"
    if attrs.get("messaging.operation") in ("publish", "process"):
        return "jms"
    return "other"


def shape(path):
    counts = collections.Counter()
    for line in open(path):
        if not line.strip():
            continue
        for rs in json.loads(line)["resourceSpans"]:
            for ss in rs["scopeSpans"]:
                for s in ss["spans"]:
                    attrs = {a["key"]: next(iter(a["value"].values())) for a in s.get("attributes", [])}
                    kind = s.get("kind")
                    if kind == 3 and "{" in attrs.get("uri", "") and "url.template" not in attrs:
                        counts["client uri " + attrs["uri"]] += 1
                    elif kind in (4, 5) and "messaging.system" not in attrs and "messaging.system.name" not in attrs:
                        counts["%s %s" % ("producer" if kind == 4 else "consumer", spring_family(attrs))] += 1
    for label, n in sorted(counts.items()):
        print("%s\t%d" % (label, n))


if __name__ == "__main__":
    {"findings": findings, "shape": shape}[sys.argv[1]](sys.argv[2])
