#!/usr/bin/env python3
"""Spike B: map Valhalla's costing-option space.

The question this answers: which costing options actually produce a *different
route*, and on which kinds of trip? Intent expressiveness (ARCHITECTURE.md §3)
is bounded by that answer, so it is measured rather than assumed.

For every (trip, option-set) pair we record distance, duration, Valhalla's own
has_toll/has_highway flags, and a geometric divergence score against the
baseline route.

Divergence is a Jaccard distance over ~50 m grid cells covering each route's
geometry, after densifying the polyline so that a sparsely-sampled motorway is
not mistaken for a different road. 1.0 means "identical path", 0.0 means "no
shared ground".

    python3 costing_matrix.py --url http://localhost:8002 > results.json

Stdlib only, on purpose: this must run anywhere without a venv.
"""

import argparse
import json
import math
import os
import sys
import time
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))

# Grid resolution for the divergence metric, and the interpolation step used to
# densify geometry before snapping. Both in metres.
CELL_M = 50.0
STEP_M = 25.0

# Trips longer than this (straight-line) skip the human-powered profiles, where
# a route would be both slow to compute and meaningless.
SLOW_PROFILE_MAX_KM = 40.0

# A rough stand-in for a Marseille ZFE, used only to check that
# exclude_polygons is honoured. Three constraints learned the hard way:
#   - Valhalla wants [lon, lat] here, unlike locations, which are lat/lon
#     keyed. That asymmetry is a real foot-gun.
#   - the ring circumference must stay under 10 km (error_code 167), so this is
#     ~2.2 km square, far smaller than a real ZFE.
#   - neither endpoint may sit inside the ring, so it is placed mid-route on the
#     Saint-Charles → Prado trip only.
# A real ZFE is therefore NOT expressible as a single exclude_polygons ring.
MARSEILLE_ZFE = [[
    [5.3714, 43.2771], [5.3986, 43.2771], [5.3986, 43.2969],
    [5.3714, 43.2969], [5.3714, 43.2771],
]]


def variants(trip):
    """Option sets to try for a given trip, as (label, request-patch) pairs."""
    v = [
        ("baseline",       {}),
        ("no_tolls",       {"costing_options": {"auto": {"use_tolls": 0}}}),
        ("no_highways",    {"costing_options": {"auto": {"use_highways": 0}}}),
        ("shortest",       {"costing_options": {"auto": {"shortest": True}}}),
        ("low_stress",     {"costing_options": {"auto": {
            "use_highways": 0.1, "use_tolls": 0, "use_living_streets": 0.3}}}),
        ("top_speed_90",   {"costing_options": {"auto": {"top_speed": 90}}}),
        ("no_ferry",       {"costing_options": {"auto": {"use_ferry": 0}}}),
        ("prefer_tracks",  {"costing_options": {"auto": {"use_tracks": 1}}}),
        # _-prefixed keys are harness-local and never sent to Valhalla.
        # Alternates arrive in a separate array, so the primary route is
        # identical by construction — score alternates[0] instead.
        ("alternates",     {"alternates": 2, "_use_alternate": True}),
        ("depart_rush",    {"date_time": {"type": 1, "value": "2026-09-15T08:00"}}),
        ("depart_night",   {"date_time": {"type": 1, "value": "2026-09-15T02:00"}}),
        ("arrive_by",      {"date_time": {"type": 2, "value": "2026-09-15T18:00"}}),
        ("truck",          {"costing": "truck"}),
        ("motorcycle",     {"costing": "motorcycle"}),
        ("bus",            {"costing": "bus"}),
    ]
    if straight_km(trip) <= SLOW_PROFILE_MAX_KM:
        v += [
            ("bicycle",    {"costing": "bicycle"}),
            ("pedestrian", {"costing": "pedestrian"}),
        ]
    if trip["id"] == "marseille-urban":
        v.append(("exclude_zfe", {"exclude_polygons": MARSEILLE_ZFE}))
    return v


def straight_km(trip):
    (a_lat, a_lon), (b_lat, b_lon) = trip["from"], trip["to"]
    return haversine_m(a_lat, a_lon, b_lat, b_lon) / 1000.0


def haversine_m(lat1, lon1, lat2, lon2):
    r = 6371000.0
    p1, p2 = math.radians(lat1), math.radians(lat2)
    dp = p2 - p1
    dl = math.radians(lon2 - lon1)
    h = math.sin(dp / 2) ** 2 + math.cos(p1) * math.cos(p2) * math.sin(dl / 2) ** 2
    return 2 * r * math.asin(math.sqrt(h))


def decode_polyline6(encoded):
    """Valhalla encodes route shape as polyline with precision 6."""
    coords, i, lat, lon = [], 0, 0, 0
    while i < len(encoded):
        for is_lat in (True, False):
            shift, result = 0, 0
            while True:
                b = ord(encoded[i]) - 63
                i += 1
                result |= (b & 0x1F) << shift
                shift += 5
                if b < 0x20:
                    break
            delta = ~(result >> 1) if result & 1 else (result >> 1)
            if is_lat:
                lat += delta
            else:
                lon += delta
        coords.append((lat / 1e6, lon / 1e6))
    return coords


def cells(coords, ref_lat):
    """Densify a polyline and snap it to a ~CELL_M grid, returning a cell set.

    Densifying matters: motorway geometry has few vertices over long straights,
    and without interpolation two routes sharing that motorway would appear to
    share almost no cells.

    `ref_lat` must be a constant for every route being compared — it sets the
    longitude cell width, and deriving it from each route's own geometry gives
    the two routes differently-sized grids whose indices cannot align. That
    produces a metric which reads 1.000 for byte-identical routes and ~0.0 for
    everything else, which is how the bug was caught.
    """
    if not coords:
        return set()
    m_per_deg_lat = 111132.0
    m_per_deg_lon = 111320.0 * math.cos(math.radians(ref_lat))
    dlat, dlon = CELL_M / m_per_deg_lat, CELL_M / m_per_deg_lon

    out = set()
    for (lat1, lon1), (lat2, lon2) in zip(coords, coords[1:]):
        seg = haversine_m(lat1, lon1, lat2, lon2)
        n = max(1, int(seg / STEP_M))
        for k in range(n + 1):
            t = k / n
            lat, lon = lat1 + (lat2 - lat1) * t, lon1 + (lon2 - lon1) * t
            out.add((int(lat / dlat), int(lon / dlon)))
    return out


def jaccard(a, b):
    if not a or not b:
        return 0.0
    return len(a & b) / len(a | b)


def route(base_url, trip, patch, timeout=180):
    req_body = {
        "locations": [
            {"lat": trip["from"][0], "lon": trip["from"][1]},
            {"lat": trip["to"][0], "lon": trip["to"][1]},
        ],
        "costing": patch.get("costing", "auto"),
        "directions_options": {"units": "kilometers", "language": "fr-FR"},
    }
    for key, value in patch.items():
        if key != "costing" and not key.startswith("_"):
            req_body[key] = value

    # costing_options is keyed by profile name; when the profile is overridden
    # the auto-keyed block would be silently ignored, so re-key it.
    if "costing_options" in req_body and req_body["costing"] != "auto":
        opts = req_body["costing_options"].get("auto")
        if opts:
            req_body["costing_options"] = {req_body["costing"]: opts}

    data = json.dumps(req_body).encode()
    request = urllib.request.Request(
        f"{base_url}/route", data=data,
        headers={"Content-Type": "application/json"},
    )
    started = time.monotonic()
    with urllib.request.urlopen(request, timeout=timeout) as response:
        payload = json.load(response)
    payload["_server_ms"] = round((time.monotonic() - started) * 1000)
    return payload


def summarise(payload, ref_lat, use_alternate=False):
    n_alternates = len(payload.get("alternates", []))
    if use_alternate and n_alternates:
        trip = payload["alternates"][0]["trip"]
    else:
        trip = payload["trip"]
    summary = trip["summary"]
    shape = []
    for leg in trip["legs"]:
        shape.extend(decode_polyline6(leg["shape"]))
    return {
        "km": round(summary["length"], 2),
        "min": round(summary["time"] / 60.0, 1),
        "has_toll": bool(summary.get("has_toll")),
        "has_highway": bool(summary.get("has_highway")),
        "has_ferry": bool(summary.get("has_ferry")),
        "server_ms": payload["_server_ms"],
        "alternates": n_alternates,
        "scored": "alternate[0]" if (use_alternate and n_alternates) else "primary",
        "_cells": cells(shape, ref_lat),
    }


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--url", default="http://localhost:8002")
    parser.add_argument("--trips", default=os.path.join(HERE, "trips.json"))
    parser.add_argument("--only", help="restrict to one trip id")
    args = parser.parse_args()

    with open(args.trips) as fh:
        trips = json.load(fh)
    if args.only:
        trips = [t for t in trips if t["id"] == args.only]

    results = []
    for trip in trips:
        print(f"\n=== {trip['name']}", file=sys.stderr)
        baseline_cells = None
        # One reference latitude per trip, shared by every variant, so all
        # routes for this trip are snapped to the same grid.
        ref_lat = (trip["from"][0] + trip["to"][0]) / 2.0
        for label, patch in variants(trip):
            row = {"trip": trip["id"], "variant": label}
            try:
                got = summarise(
                    route(args.url, trip, patch), ref_lat,
                    use_alternate=patch.get("_use_alternate", False),
                )
            except urllib.error.HTTPError as exc:
                body = exc.read().decode(errors="replace")[:200]
                row["error"] = f"HTTP {exc.code}: {body}"
                print(f"  {label:14s} ERROR {row['error']}", file=sys.stderr)
                results.append(row)
                continue
            except Exception as exc:                     # noqa: BLE001
                row["error"] = f"{type(exc).__name__}: {exc}"
                print(f"  {label:14s} ERROR {row['error']}", file=sys.stderr)
                results.append(row)
                continue

            these = got.pop("_cells")
            if label == "baseline":
                baseline_cells = these
            row.update(got)
            row["overlap"] = round(jaccard(baseline_cells, these), 3)
            results.append(row)
            print(
                f"  {label:14s} {row['km']:7.2f} km  {row['min']:6.1f} min  "
                f"overlap={row['overlap']:.3f}  toll={int(row['has_toll'])} "
                f"hw={int(row['has_highway'])}  {row['server_ms']} ms",
                file=sys.stderr,
            )
    json.dump(results, sys.stdout, indent=2)
    print(file=sys.stdout)


if __name__ == "__main__":
    main()
