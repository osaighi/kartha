#!/usr/bin/env python3
"""Re-score saved Spike C runs with a controlled vocabulary applied.

    python3 rescore.py out-*.json

Answers the question the raw score cannot: how much of the error is the model
failing to *understand* French, and how much is it failing to *guess my enum*?

Reads the saved run files, so it costs no API calls.
"""

import json
import os
import sys

import parse_intents as p

HERE = os.path.dirname(os.path.abspath(__file__))
with open(os.path.join(HERE, "vocab.json")) as fh:
    VOCAB = json.load(fh)

ALIAS = {}
for group in ("categories", "durations", "filters"):
    for canonical, variants in VOCAB[group].items():
        if canonical.startswith("_"):
            continue
        ALIAS[p.norm(canonical)] = canonical
        for variant in variants:
            ALIAS[p.norm(variant)] = canonical


def canon(value):
    if value is None:
        return None
    return ALIAS.get(p.norm(value), value)


def canon_place(place):
    if not isinstance(place, dict):
        return place
    out = dict(place)
    out["value"] = canon(place.get("value"))
    out["filters"] = sorted({canon(f) for f in place.get("filters") or []})
    return out


def canon_intent(intent):
    if intent is None:
        return None
    out = dict(intent)
    for field in ("origin", "destination"):
        if out.get(field):
            out[field] = canon_place(out[field])
    out["stops"] = [canon_place(s) for s in out.get("stops") or []]
    out["hard"] = [{**c, "value": canon(c.get("value"))} if isinstance(c, dict) else c
                   for c in out.get("hard") or []]
    return out


def main():
    paths = sys.argv[1:]
    if not paths:
        sys.exit("usage: rescore.py out-*.json")

    print("## Raw vs controlled-vocabulary scoring\n")
    print("| model | raw exact | with vocabulary | recovered |")
    print("|---|---:|---:|---:|")

    recovered_cases = {}
    for path in paths:
        run = json.load(open(path))
        n = run["n"]
        raw = run["totals"]["exact"]
        fixed = 0
        for result in run["results"]:
            fields = p.score(canon_intent(result["expected"]), canon_intent(result["actual"]))
            if all(fields.values()):
                fixed += 1
                if not result["exact"]:
                    recovered_cases.setdefault(result["id"], []).append(run["model"])
        print(f"| `{run['model']}` | {raw}/{n} ({100*raw/n:.0f}%) | "
              f"**{fixed}/{n} ({100*fixed/n:.0f}%)** | +{fixed-raw} |")

    if recovered_cases:
        print("\n### Cases recovered by vocabulary alone\n")
        print("These were never comprehension failures.\n")
        for case_id, models in sorted(recovered_cases.items()):
            print(f"- `{case_id}` — recovered for {', '.join(models)}")


if __name__ == "__main__":
    main()
