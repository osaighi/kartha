# Spike B — findings

Run on 2026-07-29. Valhalla 3.5.1, self-hosted via `ghcr.io/nilsnolde/docker-valhalla/valhalla`,
Provence-Alpes-Côte d'Azur extract (368 MB, Geofabrik 2026-07-28). 10 trips × up to 18 option sets,
160 successful requests. Raw data in `results.json`, method in [README.md](README.md).

**Headline: self-hosting is easy and fast to query, but the option space that makes intent expressible
is far narrower than assumed — and two capabilities the roadmap depends on are simply absent.**

---

## 1. Self-hosting works. The build is much slower than published figures.

| | |
|---|---|
| Extract | 368 MB (PACA) |
| Tile build | **2 h 06 m** (`server_threads=2`, no elevation, no admins, ~1.5 GB RAM available) |
| Tile output | 306 MB `valhalla_tiles.tar` |
| Query latency | **median 94 ms, p90 226 ms, max 630 ms** (n=160, warm, single-threaded client) |
| Failures | none; zero container restarts, no OOM kill |

Two hours, not the "15–20 minutes for a Germany-sized extract" the public write-ups quote. That figure
assumes many more cores and much more RAM than were available here — this box had 4 cores and ~1.5 GB
free, with the build capped at 2 threads. [ARCHITECTURE.md §6](../../ARCHITECTURE.md) is corrected
accordingly.

The consequence is about *iteration speed*, not production: a region rebuild is an overnight job on
modest hardware, so tile builds belong in CI with cached artefacts rather than in a developer loop.
Query performance, which is what actually matters at runtime, is excellent and leaves ample headroom
for generating several candidate routes per request.

## 2. Time-dependent routing is inert. `arriveBefore` cannot be evaluated.

The single most consequential result.

| variant | trips | identical route | median Δ duration |
|---|---:|---:|---:|
| `depart_rush` (08:00) | 10 | **10** | +0.0 min |
| `depart_night` (02:00) | 10 | **10** | +0.0 min |
| `arrive_by` (18:00) | 10 | **10** | +0.0 min |

Not merely the same road — the same duration, to 0.1 min, on all ten trips. A vanilla self-hosted
Valhalla has no traffic or predicted-speed data, so `date_time` changes nothing.

This directly breaks a hard constraint in the `TripIntent` design. "Je dois récupérer un colis avant
18 h" requires knowing that a 40-minute trip becomes 65 minutes at 17:20, and the engine as built
cannot distinguish the two. Deadline feasibility is not a scoring refinement that can be added later;
it needs a data source that does not exist in this stack.

**Consequence:** Phase 2's `arriveBefore` work acquires a hard prerequisite — either Valhalla
predicted speeds (a separate traffic tile build) or a live-traffic adapter behind `RoutingPort`. Until
then, any deadline promise the product makes would be fiction. Also worth noting: "je préfère rouler
de nuit" is unaffected by this, because it is a *preference over departure time*, not a
traffic-dependent computation — it belongs in the planner, not the routing request.

## 3. The usable option vocabulary is about five levers, not dozens

`overlap` is Jaccard similarity of ~50 m grid cells against the trip's baseline route: `1.000` = the
option changed nothing; `< 0.50` = a genuinely different route.

| option | trips | identical | different | median overlap | median Δmin | verdict |
|---|---:|---:|---:|---:|---:|---|
| `use_highways: 0` | 10 | 1 | 9 | 0.170 | +3.1 | **strongest lever** |
| `low_stress` (combined) | 10 | 1 | 8 | 0.170 | +2.1 | tracks `use_highways` — adds nothing |
| `shortest: true` | 10 | 0 | 10 | 0.296 | +8.4 | reliable but expensive |
| `alternates: 2` | 10 | 1 | 9 | 0.343 | +2.9 | **best value per request** |
| `use_tolls: 0` | 10 | 5 | 5 | 0.843 | +0.0 | works, but only where tolls exist |
| `truck` profile | 10 | 2 | 4 | 0.689 | +1.5 | 3 infeasible — see §6 |
| `exclude_polygons` | 1 | 0 | 1 | 0.230 | +4.4 | works, severely capped — see §7 |
| `top_speed: 90` | 10 | 6 | 4 | 1.000 | +0.5 | only bites on fast roads |
| `motorcycle` / `bus` | 10 | 9 | 0 | 1.000 | +0.0 | **inert** |
| `use_tracks: 1` | 10 | **10** | 0 | 1.000 | +0.0 | **inert** |
| `use_ferry: 0` | 10 | **10** | 0 | 1.000 | +0.0 | inert (land extract — expected) |

So the real vocabulary is: **`use_highways`, `use_tolls`, `shortest`, `alternates`,
`exclude_polygons`, and the profile switch.** `TripIntent.soft` in
[ARCHITECTURE.md §3](../../ARCHITECTURE.md) was written as though a rich continuous option space were
available to sample. It is not. Most option combinations collapse onto the same road, and `low_stress`
— which I built as a composite of three options — produced results indistinguishable from
`use_highways: 0` alone on every trip.

The design still holds, but the weight has to move: **intent expressiveness comes overwhelmingly from
our scoring layer, not from the routing engine's options.** The engine's job is to produce a handful
of plausible candidates; discrimination between them is ours.

## 4. `alternates` is the best candidate generator

One request, no option guesswork, and on 9 of 10 trips the first alternate was a genuinely different
route (median overlap 0.343, median +2.9 min — a real alternative, not a detour).

Alternates returned per trip: 2 on six trips, 1 on three, **0 on Digne → Barcelonnette**.

Candidate generation should therefore be `alternates: N` plus roughly four targeted option sets, not
a sampled matrix over the option space. That is a much cheaper planner than the one implied by the
architecture doc, and at ~94 ms median per request, generating 5–6 candidates per intent stays well
inside an interactive budget.

## 5. Valhalla's default route is not the fastest route

On two independent Marseille trips the default `auto` costing returned a route that is longer, slower
**and** tolled, by Valhalla's own reported numbers:

| trip | default | `use_tolls: 0` |
|---|---|---|
| Saint-Charles → Prado | 7.6 km, 10.1 min, tolled | **4.9 km, 7.7 min, free** |
| Vieux-Port → Cassis | 26.4 km, 26.9 min, tolled | **23.1 km, 23.6 min, free** |

Both routes use the Prado-Carénage tunnel. The likely explanation — stated as a hypothesis, not a
verified fact — is that Valhalla's internal cost includes turn and intersection penalties that the
reported `time` does not fully reflect, so a tunnel bypassing dozens of urban intersections wins on
cost while losing on both distance and reported duration.

**Consequence:** never present the engine's default as "the fastest route". If the product offers
*fastest*, the scorer must rank candidates on reported duration explicitly. This is direct evidence
for the decision to keep scoring in our own code rather than delegating it to the engine's cost model
— and it is exactly the kind of quiet wrongness that would have shipped unnoticed.

## 6. Infeasibility is real and must be surfaced

The `truck` profile returned `error_code 442 "No path could be found"` on 3 of 10 trips
(Avignon → Arles, Nice → Isola 2000, Saint-Charles → Prado). Plausible in every case: truck
restrictions on urban and mountain approaches.

An engine that says "no path exists" is giving the correct answer, and the product must relay it as
such. This confirms the hard-versus-soft constraint split: a hard constraint that cannot be satisfied
is a reportable outcome, not something to approximate.

## 7. A real ZFE is not expressible with `exclude_polygons`

The mechanism works — a mid-route exclusion pushed Saint-Charles → Prado from 7.6 km to 10.6 km
(overlap 0.230). But it is hemmed in by two hard limits:

- **10 km maximum ring circumference** (`error_code 167`). My first attempt, a 4.6 × 3.2 km box, was
  rejected. The working ring is ~2.2 km square — far smaller than Marseille's actual ZFE.
- **Neither endpoint may lie inside the ring**, which rules out the common real case of driving out of
  a low-emission zone.

So ZFE support is not a config flag; it needs either many small rings or a custom-costing approach.
Anything in the roadmap that assumed "ZFE = exclude a polygon" needs rescoping.

Related foot-gun worth recording: `locations` are `{lat, lon}` keyed objects while `exclude_polygons`
takes `[lon, lat]` arrays. Silent, and easy to get backwards.

## 8. Option sensitivity is a function of network density

Digne-les-Bains → Barcelonnette, an Alpine corridor, barely responded to anything: only `shortest`
(0.775) and `truck` (0.964) deviated at all, and `alternates` returned **zero** alternatives. Urban
and coastal trips, by contrast, responded to almost every lever.

Intent expressiveness therefore varies by geography, and "there is only one sensible road" is a
legitimate outcome the UI must handle gracefully rather than presenting a meaningless choice of
near-identical routes.

## 9. Method note: the first run's numbers were wrong

The first pass produced a metric that was bimodal — exactly `1.000` or near-zero, with almost nothing
in between. Two ~90 km mountain routes cannot share 2% of their path, which is what exposed the bug:
`cells()` derived the longitude cell width from *each route's own* mid-latitude, so any two differing
routes were snapped to differently-sized grids whose indices could not align. `1.000` appeared only
for byte-identical geometry.

Two further bugs surfaced from the same data: the `alternates` variant was scoring the *primary*
route (identical by construction) while Valhalla had in fact returned 2 alternates on most trips, and
the ZFE polygon exceeded the circumference cap. All three are fixed, the grid is now pinned to one
reference latitude per trip, and the metric is unit-checked (identical → 1.0, 300 m parallel offset →
0.0, half-shared path → 0.279).

Recorded because the failure mode is instructive: the harness looked like it was working, and only the
*shape of the distribution* gave it away.

## What this changes

| Document | Change |
|---|---|
| [ARCHITECTURE.md §3](../../ARCHITECTURE.md) | Candidate generation is `alternates` + ~4 option sets, not option-space sampling. Intent expressiveness lives in scorers, not engine options. |
| [ARCHITECTURE.md §3](../../ARCHITECTURE.md) | "Scenic" has no costing lever at all — `use_tracks` is inert. It must be a geometry scorer, and needs elevation data (skipped in this build). |
| [ARCHITECTURE.md §6](../../ARCHITECTURE.md) | Build time corrected: 2 h 06 m for 368 MB on constrained hardware, not 15–20 min. |
| [ROADMAP.md Phase 2](../../ROADMAP.md) | `arriveBefore` gains a hard prerequisite: traffic or predicted-speed data. Cannot ship without it. |
| [ROADMAP.md Phase 2](../../ROADMAP.md) | ZFE rescoped — `exclude_polygons` cannot express a real zone. |

## Not answered here

- **Elevation.** Built with `build_elevation=False` to fit in available RAM, so nothing was learned
  about the climb to Isola 2000 — the trip chosen precisely to stress it. Both the scenic and EV
  scorers depend on this. Needs a re-run with elevation enabled on a larger box.
- **Traffic.** Whether Valhalla predicted speeds are sufficient for `arriveBefore`, or a commercial
  traffic provider is required. This is now the highest-value open question.
- **`admins`.** Built off, so border and country-rule behaviour is untested. Irrelevant within one
  region, relevant for cross-border routing later.
- **Isochrone and `sources_to_targets`.** Both advertised by `/status` and both needed for corridor
  POI search (`« un café avec parking »`); neither was exercised.
