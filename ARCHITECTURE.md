# Kartha — Architecture

Companion to [VISION.md](VISION.md). This document records the technical shape of the system and the
reasoning behind each significant decision, so that later disagreement is with the reasoning rather
than with the code.

Written in English deliberately: the vision is a French document, but an open-source platform that
wants outside contributors needs English source, comments and issues.

**Status:** proposal. Nothing here is built yet. Decisions marked ⚠ depend on a Phase 0 spike.

---

## 1. The one idea worth building first

The vision lists six agents, nine APIs, a plugin marketplace, two car platforms and seventeen plugin
examples. Almost all of it already exists somewhere in open source. Exactly one thing does not:

> Turning an expressed *intention* into a routed trip that respects it.

Every architectural choice below is judged by one question — does it make that loop better, or does it
only make the platform look bigger? The plugin API, the marketplace and five of the six agents fail
that test today, so they are deliberately deferred (§9).

## 2. Layering

The hard constraint that shapes everything: **the domain must be pure Dart with no Flutter import.**
Phone UI, CarPlay, Android Auto, a CLI and a future server all need the same planning logic, and the
vision's own rule — *aucune logique métier dupliquée* — is only achievable if that logic lives in a
place none of those surfaces owns.

```
┌────────────────────────────────────────────────────────────────┐
│ surfaces    app (Flutter) · CLI · Android Auto · CarPlay       │
├────────────────────────────────────────────────────────────────┤
│ core        intent · planner · scorers · trip model            │  pure Dart, no Flutter
│             (zero I/O — everything comes in through ports)     │  runs on the Dart VM in tests
├────────────────────────────────────────────────────────────────┤
│ ports       RoutingPort · PlacesPort · TilesPort · LlmPort     │  abstract, capability-declaring
├────────────────────────────────────────────────────────────────┤
│ adapters    valhalla · graphhopper · overpass · nominatim ·    │
│             anthropic · openai · ollama · maplibre             │
├────────────────────────────────────────────────────────────────┤
│ navigation  Ferrostar (Rust): snapping, off-route, maneuvers   │  shared by phone + car surfaces
└────────────────────────────────────────────────────────────────┘
```

Suggested monorepo, `melos`-managed:

```
packages/
  core/              # domain + planner + scorers. dev_dependency: test only.
  ports/             # abstract interfaces + capability descriptors
  routing_valhalla/  # first RoutingPort adapter
  places_osm/        # Overpass + Nominatim PlacesPort
  llm/               # LlmPort + anthropic/openai/ollama adapters
  nav_ferrostar/     # ⚠ flutter_rust_bridge binding to the Rust core
  app/               # Flutter application
  cli/               # `kartha route "ramène-moi à la maison"` — planner without a UI
```

The CLI is not a nicety. It is how the planner gets tested and demoed without touching a phone, and
it is the fastest path to a contributor's first patch.

## 3. The intent pipeline

The central decision, and the one most likely to be got wrong: **the LLM parses, it does not plan.**

```mermaid
flowchart LR
  A["utterance<br/>« un café avec parking »"] --> B[LLM: parse]
  B --> C["TripIntent<br/>(typed, validated)"]
  C --> D[resolve: geocode + POI corridor search]
  D --> E[generate: N candidate routes<br/>varying costing options]
  E --> F["score: deterministic,<br/>weighted by intent"]
  F --> G[chosen trip + rejected alternatives]
  G --> H["LLM: explain<br/>(optional, one sentence)"]
```

The model appears only at the two boundaries. It never sees the road graph, never emits coordinates,
never ranks routes. That buys four things:

- **Testability.** `TripIntent` is a fixture. Parsing quality and planning quality are measured
  separately, and the planner is tested with no model in the loop at all.
- **Small-model viability.** A 7B local model can fill a validated schema; it cannot weigh detour
  cost against a closing time. Putting planning in code is what makes the Privacy First principle
  survivable rather than aspirational.
- **Auditability.** "Why this route?" is answered by a scoring breakdown, not by asking a model to
  rationalise its own output.
- **Graceful degradation.** A rule-based parser handles the frequent intents ("ramène-moi à la
  maison") with no model at all, which is also the offline path.

### The port cannot rely on provider-side schema enforcement

`LlmPort` returns a *validated* `TripIntent`, but it must not assume the provider can enforce a schema.
**Ollama Cloud does not support structured outputs** — the documentation states it plainly — and its
tool-calling support on cloud models is undocumented. Anthropic and local Ollama both offer native
constrained output; the chosen default provider does not.

So the port's contract is "utterance + schema → validated object", implemented as schema-in-prompt →
parse → validate → bounded retry, with native constrained decoding used as an *optimisation* where a
provider declares it. That is the same capability-declaring pattern as §4:

```dart
enum LlmCapability { nativeSchema, toolCalling, streaming, vision }
```

This is the more robust design regardless of provider — a validator you own catches malformed output
from *any* model, including ones that claim schema support.

> **Measured** ([Spike C §2](spikes/spike-c-intent/FINDINGS.md)): the retry cost is **zero**. Across
> 153 requests on three Ollama Cloud models, every response was bare, valid, schema-conforming JSON on
> the first attempt — no retries, no markdown fences, no validation failures. Keep the retry path as
> insurance, not as a hot path. One correction it did force: **transport retries and validation
> retries are different things** and need separate handling, since a network timeout is currently
> scored as a parse failure.

**`TripIntent` v1 exists and is measured.** Spike C found that 10 of 12 remaining parse errors traced
to ambiguities in the schema rather than model error. v1 resolves all eight
([schema.json](spikes/spike-c-intent/schema.json)) and took `gemma4:31b` from 73% to **96%**. The
decisions worth carrying into the Dart type:

- **Three destination states, not two.** `null` (no journey requested — the utterance modifies the
  current trip), `unspecified` (journey requested, endpoint open), or a named/described place. v0
  conflated the first two and every model guessed differently.
- **Stop-versus-destination is decided by an en-route marker** — *« passe par »*, *« sur la route »*,
  *« avant de rentrer »*. Without one, a lone place is the destination. Decidable from the sentence
  alone, which is the property that matters: the parser never needs trip context.
- **Proximity is a weight, not a filter.** *« la plus proche »* → `soft.short`. The models argued this
  by construction in v0 and they were right — a weight is actionable by the planner, a filter string
  is not.
- **`saved` covers only `home` and `work`.** Whether *« l'école »* is a personal place is unknowable
  from the sentence; the resolver matches categories against the user's saved places afterwards.
- **Closed vocabularies** for POI categories, filters and vehicle profiles, with fixed value formats.
  Every open field in v0 was filled differently by every model.

One caution the exercise produced: schema edits have non-local effects. A single clause —
*"`avoid_*` — omit the value entirely"* — silently made all three models drop the zone name from
`avoid_zfe`, and it was caught only by diffing against the previous run. Keep the golden corpus and
the previous results; changes to this schema are not locally reviewable.

### TripIntent

The schema is the real product surface — more consequential than any of the nine proposed APIs.
First cut:

```dart
class TripIntent {
  Place? origin;                     // null = current location
  Destination destination;           // named place, saved place, or an underspecified category
  List<StopRequest> stops;           // "passer devant un supermarché", "récupérer un colis"
  List<HardConstraint> hard;         // arriveBefore, maxRange, avoidTolls, vehicleProfile, ZFE
  Map<SoftPreference, double> soft;  // scenic, lowStress, night, fuelEconomy — weights, not booleans
}
```

Two properties matter. **Hard and soft constraints are different kinds.** A hard constraint makes a
route infeasible and must be reported as such — "you cannot reach the parcel locker before 18:00" is
the correct answer to a request, and a GPS that silently returns a route arriving at 18:20 has failed.
Soft preferences are weights in the objective function. Collapsing the two into one list is the
mistake that makes an intent-aware router feel unpredictable.

**Underspecified destinations are first-class.** "Un café avec parking" has no coordinates at parse
time. Resolution is a corridor search over a first-pass route, not a geocode. Modelling this as
`Destination.category(...)` rather than forcing the parser to guess a location is what separates this
design from a chat wrapper around a search box.

### Candidate generation

> Revised after measurement — see [Spike B findings §3–4](spikes/spike-b-valhalla/FINDINGS.md).

The original plan was to sample Valhalla's costing-option space according to the intent. Measurement
says that space is much narrower than it looks: of eighteen option sets tried across ten real trips,
only **`use_highways`, `use_tolls`, `shortest`, `alternates`, `exclude_polygons` and the profile
switch** reliably change the route. `use_tracks`, `use_ferry`, `motorcycle` and `bus` were inert on all
ten trips, and a hand-built `low_stress` composite of three options was indistinguishable from
`use_highways: 0` alone.

So candidate generation is **`alternates: N` plus about four targeted option sets** — not a sampled
matrix. `alternates` alone produced a genuinely different route on 9 of 10 trips for one request. At a
median 94 ms per query, 5–6 candidates per intent fits comfortably in an interactive budget.

The weight therefore shifts: **intent expressiveness comes overwhelmingly from our scoring layer, not
from the engine's options.** The engine produces a few plausible candidates; discrimination between
them is ours. The routing port must still avoid flattening to a lowest-common-denominator
`route(from, to)` (§4) — but it is carrying less than first assumed.

Two specific consequences. **"Belle route" has no costing lever at all** — `use_tracks` changed nothing
on any trip, so scenic routing must be a geometry scorer over elevation, curvature and land cover.
And **the engine's default route is not the fastest route**: on two Marseille trips the default was
longer, slower *and* tolled than the `use_tolls: 0` variant, so "fastest" must be an explicit ranking
on reported duration rather than whatever the engine returns by default.

### Scoring

Deterministic, weighted, explainable. Each scorer is a small pure function over a candidate route:
duration, energy/fuel, deadline feasibility, POI utility, a stress proxy (junction density, road
class mix, unprotected left turns), scenery, weather exposure. `TripIntent.soft` supplies the weights.

This is also the honest answer to "six agents": Route Agent, City Agent and Safety Agent are not
agents. They are **scorers and data sources over one pipeline**. Only EV and Travel genuinely need a
multi-step planning loop, because only they must interleave search with routing (charge stops change
the route, which changes the charge stops). Building one pipeline plus N scorers plus two real
planners replaces six agent implementations with one testable thing — the largest simplification
available in this design.

## 4. Ports: capability-based, not lowest-common-denominator

*Chaque fournisseur peut être remplacé* has an obvious failure mode: an interface narrow enough that
every provider satisfies it is too narrow to express any intent. Valhalla's costing options,
GraphHopper's custom models and HERE's traffic all differ in kind, not just in spelling.

So each port declares what it can do, and the planner adapts:

```dart
abstract class RoutingPort {
  Set<RoutingCapability> get capabilities;   // avoidPolygons, tollControl, evProfile,
                                             // liveTraffic, isochrone, mapMatching, offline
  Future<List<RouteCandidate>> route(RouteRequest request);
}
```

The planner asks before it assumes, and degrades explicitly — a provider without `avoidPolygons`
means the "avoid this zone" intent is reported as unsupported, not silently ignored. Silent
degradation is worse than a missing feature, because the user cannot tell which they got.

Four ports now: `RoutingPort`, `PlacesPort` (geocode + POI + isochrone), `TilesPort`, `LlmPort`.
Not nine. The other five "APIs" in the vision are named after product areas rather than seams in the
code, and naming an interface before you have two implementations of it produces an interface you
will have to break.

## 5. Navigation core: build on Ferrostar ⚠

**Decision: do not write the turn-by-turn state machine.**

[Ferrostar](https://stadiamaps.github.io/ferrostar/) is a BSD-licensed Rust core that already
implements location snapping, off-route detection, maneuver advancement and instruction generation,
with official iOS and Android bindings described as production-ready, plus web and a pre-alpha React
Native. It integrates Valhalla and is explicitly vendor-neutral.

That is precisely the part of a GPS that is hard, safety-critical, and invisible when correct —
and it is also the part where a from-scratch Dart implementation would spend months and still feel
subtly broken on a real drive.

> **Validated** ([Spike A findings](spikes/spike-a-ferrostar/FINDINGS.md)): the core does the job.
> It builds in 2 minutes, ingests a real route from our own Valhalla through the OSRM format — the
> only parser Ferrostar ships — and drives 25/25 maneuvers to arrival with zero spurious off-route
> over 3 223 updates. Two things to carry forward: **off-route detection lags one location update**
> (it is computed from the previous state, which nearly made us record a false failure), and the
> controller is documented as *"a pure type (no interior mutability)"* with a
> `(location, state) -> state` contract. That purity is the best possible news for an FFI — nothing
> mutable is shared — but it means **the Dart side owns the `NavState`**, and that must be a
> deliberate decision in `nav_ferrostar` rather than an accident.

**There is no Flutter binding.** This is the single largest technical risk in the plan, and the
reason Phase 0 exists. Two paths:

| | `flutter_rust_bridge` shim | Platform channels to the native bindings |
|---|---|---|
| Work | One Rust shim crate, one Dart API; NDK + iOS cross-compilation to set up | Swift and Kotlin integrations written twice |
| Maturity | frb is a Flutter Favorite; the ferrostar binding would be ours to maintain | Uses the officially production-ready bindings |
| Vision fit | One core, no duplicated logic | Duplicates exactly what the vision forbids |
| Car surfaces | Rust core also reachable natively via UniFFI | Already native |

**Decided: `flutter_rust_bridge`.** Measured, not argued
([Spike A §6](spikes/spike-a-ferrostar/FINDINGS.md)) — the binding was built and benchmarked over
3 226 GPS ticks on a real route:

| | µs/tick | FFI overhead |
|---|---:|---:|
| Rust-only loop (baseline) | 84.8 | — |
| Dart, async calls (frb default) | 622.7 | +537.9 |
| Dart, `#[frb(sync)]` | **106.3** | **+21.5** |

At 1 Hz, 21.5 µs is 0.002% of the available second. Three rules follow, and they are structural
rather than optimisations:

- **The `NavState` never crosses the boundary.** It carries the remaining route geometry, so handing
  it to Dart each tick — the obvious binding, given Ferrostar's pure API — would serialise the rest
  of the route on every location update. The session lives in Rust behind `#[frb(opaque)]` and only
  a fixed-size DTO crosses. **This is what platform channels cannot do**: their codec serialises
  everything, with no opaque-handle escape. The comparison is settled by design as much as by the
  numbers.
- **Mark the hot path `sync`.** frb defaults to a worker-thread handoff that dominates a call this
  cheap — a free 5.9× that would otherwise be left on the table. Keep async for genuinely long work:
  route parsing, recalculation.
- **Dart owns a handle, not the state.** This resolves the caveat above: the purity of Ferrostar's
  API is preserved inside Rust, and Dart never has to manage it.

The choice does not box in CarPlay or Android Auto — those surfaces render natively anyway and can
bind the *same* Rust crate through UniFFI. One core, two binding generators.

Publishing that binding as a package is also the most credible opening move for a project that wants
an ecosystem: a real contribution upstream of your own app, useful to people who will never install
it.

## 6. Verified stack notes

Checked against pub.dev and vendor documentation on 2026-07-29:

- **`maplibre_gl` 0.26.2** — verified publisher `maplibre.org`, Android/iOS/web, released ~40 days
  ago, actively maintained. A fork of `flutter-mapbox-gl`, no proprietary token required. This is the
  map layer.
- **Background location is a licensing trap.** `flutter_background_geolocation` 5.5.0 is the mature
  option (843 likes) and is Apache-2.0 in source, **but requires a paid licence for Android release
  builds** — incompatible with an open-source project that expects others to build and ship it.
  Alternatives: `background_locator_2`, or a thin first-party foreground-service plugin. Decide in
  Phase 1; the port abstraction (`LocationPort`) keeps the choice reversible.
- **Valhalla self-hosting is easy to run and slow to build.** Measured, not quoted: a 368 MB PACA
  extract took **2 h 06 m** to build tiles on 4 cores with ~1.5 GB free RAM and `server_threads=2`,
  producing a 306 MB tileset — not the 15–20 minutes the public write-ups quote for a Germany-sized
  extract, which assume far more hardware. Query latency is excellent: median 94 ms, p90 226 ms over
  160 requests. The consequence is about iteration speed, so tile builds belong in CI with cached
  artefacts, never in a developer loop. `nilsnolde/docker-valhalla` works out of the box.
- **Time-dependent routing does nothing without traffic data.** `date_time` produced identical routes
  *and identical durations* on all ten trips. `arriveBefore` is therefore unimplementable on a vanilla
  self-hosted Valhalla — it needs predicted-speed tiles or a live-traffic adapter. See
  [Spike B findings §2](spikes/spike-b-valhalla/FINDINGS.md).
- **`exclude_polygons` cannot express a real ZFE.** Rings are capped at 10 km circumference and
  neither endpoint may sit inside one, which rules out driving out of a low-emission zone. ZFE support
  needs many small rings or custom costing — not a config flag.
- **Routing engine licences:** Valhalla MIT, MapLibre BSD-3, Ferrostar BSD, GraphHopper core
  Apache-2.0 (verify module-level terms before depending on it). OSM data is **ODbL** — share-alike
  obligations attach to derived databases, which is a real constraint on community reports and on
  redistributing tiles, not a footnote.
- **Repository licence: Apache-2.0.** It carries a patent grant and is friendly to the plugin and
  commercial ecosystem the vision wants. A copyleft licence would be actively hostile to it.
- **Default parser: `gemma4:31b`, via Ollama Cloud.** Chosen in
  [Spike C](spikes/spike-c-intent/FINDINGS.md): most accurate of the models tested (76% schema-exact,
  ~96% comprehension) and 4.5× faster than the runner-up at the same weight class. Gemma 4 is the
  first Gemma release under **Apache 2.0** — the same licence as this repository — so the weights can
  be redistributed, fine-tuned and self-hosted, which is what keeps the tier-1/tier-2 privacy path
  open. Two limits worth knowing: Apache 2.0 covers the *weights*, not the training data or pipeline,
  so this is open-weight rather than open-source in the strict sense; and it grants no trademark
  rights, so nothing we ship may be named or branded "Gemma".

## 7. CarPlay and Android Auto: the ordering must invert

The vision presents CarPlay first. That is not available as an engineering choice:

- `flutter_carplay` 1.6.4 supports list, grid, tab-bar, POI, search and other templates, and
  **explicitly does not support the Map template.**
- CarPlay turn-by-turn requires the `com.apple.developer.carplay-maps` entitlement, granted by Apple
  case-by-case with no published SLA, for exactly one declared category — and Apple is documented as
  reluctant to grant it to an app that barely exists.

So CarPlay navigation is gated on a substantive shipped iPhone app plus an external approval, no
matter how much engineering is thrown at it. **Android Auto comes first** (Android for Cars App
Library `NavigationTemplate`, Play Store navigation-category review — a review, not a grant), and the
CarPlay entitlement is applied for only once there is an app worth approving.

Google's `google_navigation_flutter` handles both car platforms but is built on the proprietary Google
Navigation SDK, which contradicts the project's first principle. Noted as the escape hatch it is, not
as a plan.

## 8. Privacy: a budget, not a slogan

"Privacy First" and "réserver un restaurant / comprendre le calendrier" pull in opposite directions,
and unresolved tension becomes an accidental decision later. Resolve it explicitly with three
declared tiers, chosen per feature and visible to the user:

1. **On-device** — rule-based intent parsing, local Valhalla tiles, snapping, scoring. No egress.
2. **Self-hosted** — the user's own or the project's routing and tile servers. Coordinates leave the
   device; identity does not.
3. **Third-party** — cloud LLMs, booking, live traffic. Requires per-feature consent and must
   degrade to tier 1 or 2 when refused.

**Ollama Cloud is tier 3, not tier 1.** The default LLM provider is Ollama *Cloud*, which is a
third-party hosted service: utterances leave the device, and utterances are unusually revealing — a
destination is a home address, a pattern of them is a daily routine. Naming the tier honestly is the
point of having tiers; the vision's *les traitements locaux sont privilégiés* is, for now, a migration
path rather than a present fact.

What keeps that path open is **weight portability**. Ollama Cloud serves open-weights models —
`deepseek-v4`, `qwen3.5` (up to 122b), `gpt-oss`, `mistral-large-3`, `gemma4` — that can later run
self-hosted (tier 2) or on-device (tier 1) with the *same prompts and the same golden-corpus scores*.
That yields a concrete design rule:

> **Prefer cloud models whose weights we could also run ourselves.** A model that exists only as a
> hosted API (`gemini-3-flash-preview` on the same catalogue) is a one-way door and must not become
> the default.

Choosing a portable model costs nothing today and preserves the option to move down the tiers without
re-tuning anything.

Every feature declares its tier in code, and the app can show what a given trip transmitted. That is
a differentiator that is genuinely hard for an incumbent to copy, and it costs almost nothing to
build in from the start — versus being impossible to retrofit.

Offline routing (tier 1 routing) means on-device Valhalla, i.e. bundling a C++ engine and
country-scale tiles. Real, valuable, and correctly a Phase 5 concern.

## 9. Deliberately not built yet

Not "later" as politeness — these are commitments to *not* spend Phase 0–4 on:

| Deferred | Why | Unblocks when |
|---|---|---|
| Plugin API | An extension point designed before a second implementation exists is an extension point you break | Two in-tree adapters for one port **and** one outside consumer asking |
| Marketplace | Needs plugins, which need an API, which needs users | Post-1.0, if demand is real |
| The other seven "APIs" | Named after product areas, not seams in the code | They fall out of ports as those stabilise |
| Community reporting | Value is proportional to user density; useless and abusable below it | Real user base, with reputation designed in from day one |
| Four of six agents | They are scorers, not agents (§3) | Never, as separate agents — as scorers, from Phase 2 |
| Seventeen plugin verticals | Zero currently have a user | After the plugin API proves itself |

## 10. Testing

The nature of this product is that its failures happen at 90 km/h with no debugger attached, so the
test strategy is part of the architecture:

- **Golden intents.** A corpus of French utterances → expected `TripIntent`. Run against every
  supported model, cloud and local. This is the regression suite for the wedge feature.
- **Recorded GPS traces.** Replay real drives through the navigation core to test snapping, off-route
  detection and rerouting deterministically. Collect traces from Phase 1 onward — you cannot get them
  retroactively.
- **Scorer unit tests.** Pure functions, trivially testable, and where route quality actually lives.
- **Adapter contract tests.** One shared suite every `RoutingPort` implementation must pass, plus a
  capability matrix. This is what makes provider swapping a fact rather than a claim.

## Open questions

1. ⚠ Does the `flutter_rust_bridge` + Ferrostar shim build and run on both platforms? (Phase 0
   Spike A; determines §5.)
2. Background location: paid-licence dependency, community package, or write our own?
3. ~~Hosted Valhalla for early development, or self-host from day one?~~ **Answered by Spike B:**
   self-host. Trivial to run, 94 ms median queries, no vendor account. Build tiles in CI.
4. **Traffic data — now the highest-value open question.** Are Valhalla predicted speeds enough for
   `arriveBefore`, or is a commercial provider required? Phase 2 cannot ship deadline handling without
   an answer.
5. How good is intent parsing with a local 7B model versus a frontier model, on the golden corpus?
   The answer decides whether Privacy First is a default or an option. (Spike C.)
6. Elevation was skipped in the Spike B build to fit in RAM, so nothing is known about its cost or
   value. Both the scenic and EV scorers depend on it.
7. Which single vertical after the core works — EV is the most valuable and most tractable, but
   confirm before committing.
