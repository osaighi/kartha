# Spike B — Valhalla self-hosting and the costing-option space

Phase 0 spike from [ROADMAP.md](../../ROADMAP.md). Two questions:

1. How much work is it to self-host Valhalla on a France extract?
2. **Which costing options actually change the route?** Intent expressiveness
   ([ARCHITECTURE.md §3](../../ARCHITECTURE.md)) is bounded by this, so it gets measured, not assumed.

Findings are in [FINDINGS.md](FINDINGS.md).

## Reproducing

Requires Docker and ~2 GB of free RAM. Nothing is installed on the host.

```bash
mkdir -p data/custom_files && cd data/custom_files
curl -LO https://download.geofabrik.de/europe/france/provence-alpes-cote-d-azur-latest.osm.pbf

docker run -dt --name valhalla_kartha -p 8002:8002 \
  -v "$PWD:/custom_files" \
  -e server_threads=2 \
  -e build_elevation=False \
  -e build_admins=False \
  -e build_time_zones=True \
  ghcr.io/nilsnolde/docker-valhalla/valhalla:latest

# tiles build on first start; watch for the service coming up
until curl -sf http://localhost:8002/status; do sleep 15; done
```

Then run the matrix:

```bash
python3 spikes/spike-b-valhalla/costing_matrix.py --url http://localhost:8002 > results.json
python3 spikes/spike-b-valhalla/report.py results.json          # markdown tables
```

`costing_matrix.py` is stdlib-only by design — no venv, runs anywhere.

## Why Provence-Alpes-Côte d'Azur

The full France extract is 4.8 GB and its tile build needs far more RAM than a laptop-class machine
has; PACA is 368 MB and carries the best variety per byte for this experiment: Marseille and Nice for
urban and ZFE cases, the A8 for tolls, the Verdon and Alpes-Maritimes for mountain and scenic routes,
and 1 800 m of climb up to Isola 2000 for the elevation-sensitive cases.

Region choice is a limitation to keep in mind when reading the results, not a neutral detail — see
[FINDINGS.md](FINDINGS.md).

## What is measured

For each of the ten trips in [trips.json](trips.json) × each option set in `variants()`:

| Field | Meaning |
|---|---|
| `km`, `min` | Valhalla's own summary |
| `has_toll`, `has_highway`, `has_ferry` | Valhalla's flags — the direct check on whether an avoidance option was honoured |
| `overlap` | Jaccard similarity of ~50 m grid cells against that trip's baseline route |
| `server_ms` | Wall-clock response time, single request, warm server |

`overlap` is the headline number:

- `1.000` — the option had **no geometric effect**. Useless for expressing intent on this trip.
- `0.90`–`0.99` — a minor deviation, probably not perceptible to a driver.
- `< 0.50` — a genuinely different route.

The polyline is densified to ~25 m before snapping, because motorway geometry has few vertices over
long straights and two routes sharing a motorway would otherwise appear to share almost no ground.
