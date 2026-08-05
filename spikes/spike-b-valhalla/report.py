#!/usr/bin/env python3
"""Turn costing_matrix.py output into readable tables.

    python3 report.py results.json

Two views: a per-trip detail table, and the summary that actually answers the
spike question — for each option, on how many trips did it move the route?
"""

import collections
import json
import sys


def load(path):
    with open(path) as fh:
        return json.load(fh)


def per_trip(rows):
    out = []
    by_trip = collections.OrderedDict()
    for row in rows:
        by_trip.setdefault(row["trip"], []).append(row)

    for trip, trip_rows in by_trip.items():
        out.append(f"\n### {trip}\n")
        out.append("| variant | km | min | overlap | toll | hw | ms |")
        out.append("|---|---:|---:|---:|:-:|:-:|---:|")
        for row in trip_rows:
            if "error" in row:
                out.append(f"| {row['variant']} | — | — | — | — | — | {row['error'][:40]} |")
                continue
            out.append(
                f"| {row['variant']} | {row['km']:.1f} | {row['min']:.1f} | "
                f"{row['overlap']:.3f} | {'Y' if row['has_toll'] else '·'} | "
                f"{'Y' if row['has_highway'] else '·'} | {row['server_ms']} |"
            )
    return out


def summary(rows):
    """For each variant: how often did it actually change the route?"""
    stats = collections.defaultdict(
        lambda: {"n": 0, "identical": 0, "minor": 0, "different": 0,
                 "errors": 0, "overlaps": [], "dmin": []}
    )
    baseline_min = {}
    for row in rows:
        if row["variant"] == "baseline" and "error" not in row:
            baseline_min[row["trip"]] = row["min"]

    for row in rows:
        if row["variant"] == "baseline":
            continue
        s = stats[row["variant"]]
        s["n"] += 1
        if "error" in row:
            s["errors"] += 1
            continue
        overlap = row["overlap"]
        s["overlaps"].append(overlap)
        if overlap >= 0.995:
            s["identical"] += 1
        elif overlap >= 0.90:
            s["minor"] += 1
        else:
            s["different"] += 1
        if row["trip"] in baseline_min:
            s["dmin"].append(row["min"] - baseline_min[row["trip"]])

    out = ["\n## Does this option change the route?\n"]
    out.append("| option | trips | identical | minor | different | median overlap | median Δmin |")
    out.append("|---|---:|---:|---:|---:|---:|---:|")

    def median(xs):
        if not xs:
            return float("nan")
        xs = sorted(xs)
        mid = len(xs) // 2
        return xs[mid] if len(xs) % 2 else (xs[mid - 1] + xs[mid]) / 2

    for variant, s in sorted(stats.items(), key=lambda kv: -median(kv[1]["overlaps"] or [1])):
        out.append(
            f"| {variant} | {s['n']} | {s['identical']} | {s['minor']} | {s['different']} | "
            f"{median(s['overlaps']):.3f} | {median(s['dmin']):+.1f} |"
        )
    if any(s["errors"] for s in stats.values()):
        out.append("\nErrors: " + ", ".join(
            f"{v}={s['errors']}" for v, s in stats.items() if s["errors"]))
    return out


def main():
    rows = load(sys.argv[1] if len(sys.argv) > 1 else "results.json")
    print("\n".join(summary(rows)))
    print("\n## Per trip")
    print("\n".join(per_trip(rows)))


if __name__ == "__main__":
    main()
