#!/usr/bin/env python3
"""Check that the verify-all-scenarios loop runs every scenario, once, and
that each place stating the scenario count states the loop's length.

Run by `make validate`. Exits 1 with one line per problem.
"""

import re
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent

# Scenarios kept runnable by hand but out of the loop, each with its reason.
EXCLUDED = {
    "memory-guard-band-release": "the working set of its trace_ttl_ms = 90000 daemon steps by 5 to 8 MiB for minutes after the warm-up, so the T leg cannot hold a 5-point band",
}

# Every sentence that quotes the count, as (file, pattern with one group).
COUNT_SITES = [
    ("Makefile", r"verify-all-scenarios:.*## Run all (\d+) scenarios"),
    ("docs/SCENARIOS.md", r"The (\d+) scenarios live under"),
    ("docs/SCENARIOS.md", r"The release gate runs all (\d+)\."),
    ("docs/SCENARIOS.md", r"`make verify-all-scenarios` includes all (\d+) scenarios"),
]


def loop_scenarios(makefile: str) -> list[str]:
    match = re.search(r"^verify-all-scenarios:.*?^\t@for s in (.*?); do", makefile, re.M | re.S)
    if not match:
        sys.exit("check-scenario-count: no `for s in ...; do` loop under verify-all-scenarios")
    return match.group(1).split()


def main() -> int:
    makefile = (ROOT / "Makefile").read_text()
    loop = loop_scenarios(makefile)
    on_disk = sorted(p.parent.name for p in (ROOT / "scenarios").glob("*/verify.sh"))
    problems = []
    duplicates = sorted({s for s in loop if loop.count(s) > 1})
    if duplicates:
        problems.append(f"listed twice in the verify-all-scenarios loop: {' '.join(duplicates)}")
    missing = sorted(set(on_disk) - set(loop) - set(EXCLUDED))
    if missing:
        problems.append(f"scenarios/<name>/verify.sh missing from the verify-all-scenarios loop: {' '.join(missing)}")
    excluded_in_loop = sorted(set(EXCLUDED) & set(loop))
    if excluded_in_loop:
        problems.append(f"excluded but still in the verify-all-scenarios loop: {' '.join(excluded_in_loop)}")
    unknown = sorted(set(loop) - set(on_disk))
    if unknown:
        problems.append(f"in the verify-all-scenarios loop without scenarios/<name>/verify.sh: {' '.join(unknown)}")
    for rel, pattern in COUNT_SITES:
        found = re.search(pattern, (ROOT / rel).read_text())
        if not found:
            problems.append(f"{rel}: no sentence matching /{pattern}/ (reworded? update COUNT_SITES)")
        elif int(found.group(1)) != len(loop):
            problems.append(f"{rel}: states {found.group(1)} scenarios, the loop runs {len(loop)}")
    for problem in problems:
        print(f"check-scenario-count: {problem}", file=sys.stderr)
    return 1 if problems else 0


if __name__ == "__main__":
    sys.exit(main())
