#!/usr/bin/env python3
"""Compare Spike C runs across models.

    python3 compare.py out-*.json

Produces the model-selection table, a per-field breakdown, and the list of
cases no model got right — which is where the schema is probably wrong rather
than the models.
"""

import collections
import json
import sys


def load(paths):
    return [json.load(open(p)) for p in paths]


def main():
    runs = load(sys.argv[1:])
    if not runs:
        sys.exit("usage: compare.py out-*.json")
    n = runs[0]["n"]

    print("## Model comparison\n")
    print("| model | exact | valid JSON | retried | format deviation | median ms |")
    print("|---|---:|---:|---:|---:|---:|")
    for run in sorted(runs, key=lambda r: -r["totals"]["exact"]):
        t = run["totals"]
        times = sorted(r["stats"].get("ms", 0) for r in run["results"])
        median = times[len(times) // 2]
        print(f"| `{run['model']}` | **{t['exact']}/{run['n']} "
              f"({100*t['exact']/run['n']:.0f}%)** | {t['valid']}/{run['n']} | "
              f"{t['retried']} | {t['repaired']} | {median} |")

    fields = sorted({f for run in runs for f in run["fields"]})
    print("\n## Per-field accuracy\n")
    print("| model | " + " | ".join(fields) + " |")
    print("|---" * (len(fields) + 1) + "|")
    for run in sorted(runs, key=lambda r: -r["totals"]["exact"]):
        cells = []
        for f in fields:
            if f in run["fields"]:
                ok, tot = run["fields"][f]
                cells.append(f"{100*ok/tot:.0f}%")
            else:
                cells.append("—")
        print(f"| `{run['model']}` | " + " | ".join(cells) + " |")

    # Accuracy by tag tells you *which kinds* of intent are hard, which matters
    # more for the roadmap than a single headline number.
    print("\n## Accuracy by tag\n")
    tags = sorted({t for run in runs for r in run["results"] for t in r["tags"]})
    print("| tag | n | " + " | ".join(f"`{r['model']}`" for r in runs) + " |")
    print("|---" * (len(runs) + 2) + "|")
    for tag in tags:
        cells, count = [], 0
        for run in runs:
            hits = [r for r in run["results"] if tag in r["tags"]]
            count = len(hits)
            cells.append(f"{sum(r['exact'] for r in hits)}/{len(hits)}")
        print(f"| {tag} | {count} | " + " | ".join(cells) + " |")

    print("\n## Cases no model got right\n")
    missed_by_all = []
    for i in range(n):
        ids = {run["results"][i]["id"] for run in runs}
        if len(ids) != 1:
            continue
        if all(not run["results"][i]["exact"] for run in runs):
            missed_by_all.append(runs[0]["results"][i])
    if not missed_by_all:
        print("_none_")
    for case in missed_by_all:
        wrong = collections.Counter()
        for run in runs:
            r = next(x for x in run["results"] if x["id"] == case["id"])
            wrong.update(f for f, ok in r["fields"].items() if not ok)
        print(f"- **{case['id']}** — _{case['utterance']}_ → wrong: "
              + ", ".join(f"{f}×{c}" for f, c in wrong.most_common()))
    print("\nWhen every model misses the same case, suspect the schema or the "
          "expectation before the models.")


if __name__ == "__main__":
    main()
