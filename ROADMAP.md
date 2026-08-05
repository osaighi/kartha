# Kartha — Roadmap

Companion to [VISION.md](VISION.md) and [ARCHITECTURE.md](ARCHITECTURE.md).

Every phase has a single **exit criterion** — an observable fact, not a checklist of code written.
A phase is not done because the tickets are closed; it is done when its criterion is true.

Durations assume one experienced developer working steadily. They are estimates, and the Phase 0
spikes exist specifically to make the later ones less fictional.

---

## Phase 0 — De-risk (≈2 weeks)

Three spikes, run before committing to the stack. Throwaway code is the expected output; the
deliverable is a decision.

**Spike A — Ferrostar binding. 🟡 Half done** (2026-07-30) —
[findings](spikes/spike-a-ferrostar/FINDINGS.md). The **core is validated**: Ferrostar 0.53 builds in
2 min (376 MB peak), parses a real route from our own Valhalla via OSRM format, advances 25/25
maneuvers to arrival with **zero** spurious off-route over 3 223 location updates, and its API is
pure state-in/state-out — the easiest possible shape to put behind an FFI.
→ *Learned:* off-route detection **lags one location update** — it is computed from the previous
state. A naive integration test concludes it is broken; ours nearly did.
→ *Decided:* **`flutter_rust_bridge`**, not platform channels. The binding was built and benchmarked
over 3 226 ticks: **21.5 µs of FFI overhead per GPS update** with `#[frb(sync)]` (5.9× cheaper than
frb's default async handoff), with the session held in Rust behind an opaque handle so `NavState` —
which carries the remaining route geometry — never crosses. Platform channels cannot express that,
having no opaque-handle escape from their codec.
→ *Still open:* Android NDK cross-compilation, iOS (needs macOS), and real-device behaviour under a
noisy GPS. Implementation on target platforms, no longer a design question.

**Spike B — Valhalla. ✅ Done** (2026-07-29) —
[findings](spikes/spike-b-valhalla/FINDINGS.md). Self-hosted on a PACA extract and measured the
costing-option space over ten real trips.
→ *Decided:* self-host (94 ms median queries, 2 h tile build → CI). The usable option vocabulary is
five levers, not dozens, so intent expressiveness must live in our scorers. Two capabilities the plan
assumed turned out to be absent: **time-dependent routing is inert without traffic data**, and
`exclude_polygons` cannot express a real ZFE. Both reshape Phase 2 below.

**Spike C — Intent parsing. ✅ Done** (2026-07-30) —
[findings](spikes/spike-c-intent/FINDINGS.md). 51 French utterances × 3 Ollama Cloud models.
→ *Decided:* **`gemma4:31b`** is the default parser — most accurate (76%) and 4.5× faster than
`gpt-oss:120b`, open weights, self-hostable.
→ The feared cost of missing structured outputs was **zero**: no retries, no format deviations, no
validation failures in 153 requests.
→ *Then:* 10 of 12 remaining misses traced to ambiguities in **my schema**, not model error. Fixing
them into **`TripIntent` v1** took `gemma4:31b` from 73% to **96%** (49/51) — about half genuine gain,
half changed expectations. Phase 2 can build on v1.
→ *Caveat carried forward:* ±2 cases of run-to-run noise at temperature 0, so treat every score as
±4 points and repeat runs before trusting small differences.

**Exit criterion:** all three questions answered in writing, with the Ferrostar path chosen and a
measured intent-accuracy number recorded as a baseline. *(2 of 3 done: Spikes B and C. Baseline
recorded: 76% schema-exact, ~96% comprehension, `gemma4:31b`. Spike A remains — it needs a Rust
toolchain and physical devices, neither available on the current machine.)*

## Phase 1 — v0.1 "one intent, one route, one screen" (≈6–8 weeks)

The smallest thing that is actually a navigation app. Deliberately narrow: Android only, French only,
car profile only, online only, one destination, no stops.

- monorepo, `core` package pure Dart, CLI that plans a trip with no UI
- MapLibre map, current location, route line, navigation camera
- text intent → `TripIntent` → Valhalla → turn-by-turn with voice via Ferrostar
- reroute on off-route
- `LocationPort` implemented, background-location decision made

**Exit criterion:** you drive a real 30-minute trip you do not know by heart, phone-only, following
only this app — no crash, no missed maneuver, no wrong turn.

That criterion is the whole point of the phase. Until it is true, nothing else in this roadmap is
worth starting, and it is the criterion most projects skip past.

## Phase 2 — v0.2 intent depth (≈6 weeks)

Now make it do the thing no other GPS does.

- ~~**traffic or predicted-speed data — a hard prerequisite**~~ **✅ resolved.** TomTom's free tier
  (20 k routing requests/month, no card) supplies predicted traffic, and it is verified live: on
  Marseille → Nice the same Tuesday runs **117.6 min departing at 03:00 against 133.9 min at 18:00**,
  where Valhalla returned one number for every hour. `arriveAt` also solves for the departure
  directly — 06:37 to be in Nice by 09:00. Adapter in
  [`packages/routing_tomtom`](packages/routing_tomtom).
  *Cost:* the one proprietary dependency in the project — each deployment brings its own key and the
  feature degrades to unavailable without one. Documented in the README rather than hidden.
- hard constraints: `arriveBefore` with genuine feasibility reporting, vehicle profile, tolls
- ZFE, rescoped: `exclude_polygons` is capped at 10 km circumference and forbids endpoints inside the
  ring, so this needs many small rings or custom costing — treat as its own piece of work
- soft preferences as weights: scenic, low-stress, night, fuel economy. Scenic has **no** engine lever
  (`use_tracks` was inert on all ten trips) so it is a geometry scorer, and needs elevation data
- candidate generation: `alternates: N` plus ~4 option sets, ranked by our scorers — including an
  explicit duration ranking, since the engine's default route is not the fastest one
- underspecified destinations and stops — corridor POI search ("un café avec parking", "passer devant
  un supermarché") via isochrone / `sources_to_targets`, neither yet exercised
- 2–3 candidate routes, scored, with the trade-off stated in one sentence
- scorers as separate pure functions; golden-intent suite in CI
- handle the single-corridor case: some geographies have no meaningful alternative, and offering a
  choice between near-identical routes is worse than offering none
- start collecting GPS traces from every drive

**Exit criterion:** of 25 held-out French intents (not the Phase 0 corpus), at least 20 produce a
route a human judges reasonable, and every infeasible request is *reported as infeasible* rather than
quietly approximated.

## Phase 3 — v0.3 robustness and the car (≈6 weeks)

- Android Auto via the Android for Cars App Library `NavigationTemplate`, sharing the Rust core
- background navigation that survives a screen lock and an incoming call
- tunnel/GPS-loss handling, traffic-aware rerouting
- iOS parity for the phone app
- first public release: Apache-2.0, README, contributor guide, published Ferrostar Flutter binding

**Exit criterion:** a week of daily commuting on Android Auto with no manual intervention — and one
outside contributor's patch merged.

## Phase 4 — v0.4 prove the provider claim (≈4 weeks)

The point at which "chaque fournisseur peut être remplacé" becomes true or is revealed as marketing.

- second `RoutingPort`: GraphHopper
- shared adapter contract test suite plus a published capability matrix
- `LlmPort` with Anthropic, OpenAI and Ollama adapters behind one interface
- **only now** extract the plugin API, from two working implementations rather than from imagination

**Exit criterion:** switching routing providers is a config change, the contract suite passes for
both, and unsupported capabilities surface as explicit messages rather than silent degradation.

## Phase 5 — v0.5 the first real vertical (≈8 weeks)

One agent that genuinely needs a planning loop, because charge stops change the route which changes
the charge stops.

- **EV Agent:** consumption model, charge-stop optimisation, arrival-SoC constraints, a live charger
  data source
- offline routing: on-device Valhalla with country-scale tiles — the privacy tier-1 payoff
- the privacy tier declaration made visible in the UI

**Exit criterion:** a real EV trip beyond single-charge range, planned by the app, completed without
manual intervention — and a full trip planned with the network disabled.

## Phase 6 — v0.6 and beyond

Sequenced, not scheduled. Each needs its predecessor to be real:

- **CarPlay** — apply for `com.apple.developer.carplay-maps` once the iPhone app is substantive.
  External approval, no controllable timeline; do not put it on a critical path.
- **Community reporting** — only above a user density that makes it useful, with reputation designed
  in from the first commit rather than bolted on.
- **Travel Agent** — the second genuine planning loop.
- **Marketplace** — only if third-party plugins actually appear.

---

## What is not on this roadmap for the first year

Stated plainly so the omissions are choices rather than drift: the marketplace, the seventeen plugin
verticals, seven of the nine APIs, community reporting at scale, and four of the six agents (which are
scorers — see [ARCHITECTURE.md §3](ARCHITECTURE.md)). Rationale and unblocking conditions are in
[ARCHITECTURE.md §9](ARCHITECTURE.md).

## The strategic bet

The vision wants to become "the Linux of navigation". Linux did not begin as a platform — it began as
a kernel that worked well enough that people showed up to extend it, and the ecosystem was a
consequence, never the plan.

The equivalent here is Phase 1's exit criterion. An app that navigates a real drive flawlessly, with
an intent parser that understands something no other GPS does, attracts contributors. A plugin API
with a marketplace and no working navigation attracts nobody.

Ship the kernel first.
