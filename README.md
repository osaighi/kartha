# Kartha

**The open-source, AI-native navigation copilot.** *You speak. The AI builds the route.*

[![License: Apache 2.0](https://img.shields.io/badge/License-Apache_2.0-blue.svg)](LICENSE)
![Platform: Android](https://img.shields.io/badge/platform-Android-3DDC84?logo=android&logoColor=white)
![Built with Flutter](https://img.shields.io/badge/built%20with-Flutter-02569B?logo=flutter&logoColor=white)
![Core: pure Dart](https://img.shields.io/badge/core-pure%20Dart-0175C2?logo=dart&logoColor=white)
[![Contributions welcome](https://img.shields.io/badge/contributions-welcome-brightgreen.svg)](CONTRIBUTING.md)

A GPS computes the fastest path. A person sometimes wants to avoid traffic, find a café with parking,
arrive before a shop closes, charge the car, or simply take a nicer road. Kartha understands the
**intent**, not just the destination.

> **Status — working Android app, early alpha.** The pure-Dart domain core is tested, the adapters
> (routing, places, weather, LLM) are wired behind ports, and the Flutter Android app runs end to end:
> spoken/typed intent → planned route → turn-by-turn guidance with a conversational copilot. iOS is
> scaffolded but not yet built; there is no community/reporting backend yet. See
> [Roadmap](#roadmap--honest-limits).

---

## Why

Every mainstream GPS answers one question — *what is the fastest way?* Kartha is built around a
different one — *what does the driver actually want?* — expressed in plain language:

- « Take me home avoiding traffic. »
- « I want an Italian restaurant with parking on the way. »
- « I only have 20 % battery. »
- « Can I still make it before 6 pm? »
- « Why are you taking me off here? »

The core technical principle: **the model interprets, it does not plan.** An LLM turns a sentence into
a typed, validated `TripIntent`; route generation, scoring, EV charge planning and rerouting are
deterministic Dart. That keeps results testable and auditable, and keeps the door open to small models
that can run locally. The single LLM does exactly three jobs — **parse** an utterance, **brief** the
driver at departure, and **answer** questions mid-drive — always grounded on facts the app assembles,
never inventing a number, place, or ETA.

## Features

Natural-language navigation, contextual on-corridor search, and a conversational assistant, on top of
a deterministic planner:

- **Natural language** — destinations, categories, "nearest open", per-trip avoids (tolls / motorways)
- **Smart planning** — arrival-time planning ("leave at…"), a break suggestion on drives over 2 h,
  EV charge-stop planning, and a "leave later, arrive sooner" hint when a jam is clearing
- **Conversational assistant** — voice or keyboard, mid-drive: "why here?", "how much am I saving?",
  "will I arrive before 6?", grounded on the live trip
- **Contextual search** — fuel/POIs **on the route** (with real detour times), restaurants open **at
  the arrival hour**, EV chargers by connector, parking near the destination
- **Learns your habits** — repeatedly avoiding tolls or preferring A-roads flips the matching default,
  with a reversible notice; learned cuisine biases restaurant search (all on-device)
- **Anticipation** — mid-drive traffic re-check with a "faster route" banner, rain-ahead alerts on the
  corridor (Open-Meteo), and an incident bypass flow
- **Explains itself** — deadline verdicts (comfortable / risky / impossible with a confidence band),
  why a preference was dropped, alternatives with time deltas
- **Guidance UX** — course-up 3-D camera with approach zoom, route-snapped chevron, speedometer with
  posted-limit alert, lane guidance, a card-based route list and full step list, day/night maps

## Architecture

Ports and adapters around a pure-Dart core (see [ARCHITECTURE.md](ARCHITECTURE.md)):

```
                 ┌──────────────┐
   utterance ──▶ │  IntentParser│ (LLM: parse · brief · answer)
                 └──────┬───────┘
                        ▼  TripIntent (typed, validated)
                 ┌──────────────┐   deterministic
                 │   Planner /  │   scoring, EV, ETA,
                 │   Composer   │   deadline, reroute
                 └──────┬───────┘
        RoutingPort ◀───┼───▶ PlacesPort ◀──▶ WeatherPort
        (TomTom /       │     (TomTom /        (Open-Meteo)
         Valhalla)      │      Nominatim)
                        ▼
        Flutter app · CLI · Android Auto  (one core, many surfaces)
```

The core has no Flutter import and no I/O — everything external arrives through a port, which is what
lets the phone UI, the CLI and Android Auto share one planner instead of duplicating it.

### Packages

| Package | Role |
| --- | --- |
| [`core`](packages/core) | Pure-Dart domain: intent, planning, scoring, guidance, EV, monitoring |
| [`app`](packages/app) | Flutter Android app (guidance, preview, assistant, settings) |
| [`cli`](packages/cli) | The full pipeline without a phone |
| [`routing_tomtom`](packages/routing_tomtom) | Traffic-aware routing, incidents, tolls, arriveAt/departAt |
| [`routing_valhalla`](packages/routing_valhalla) | Self-hosted, keyless routing; area exclusion for bypasses |
| [`routing_contract`](packages/routing_contract) | Shared contract every routing adapter must pass |
| [`places_tomtom`](packages/places_tomtom) | On-corridor & nearby search with detour times, opening hours |
| [`places_nominatim`](packages/places_nominatim) | OSM geocoding / reverse-geocoding |
| [`llm_ollama`](packages/llm_ollama) | Ollama Cloud/local adapter for the intent parser |
| [`weather_openmeteo`](packages/weather_openmeteo) | Keyless rain-along-route via Open-Meteo |

## Build & run

Requirements: Flutter (stable), JDK 21, Android SDK.

API keys are **never** committed. They are injected at build time via `--dart-define`, or entered in
the app (**Settings → API keys**). Every feature that needs a key degrades cleanly without it, and the
app reports what is missing rather than failing silently.

```bash
# Core tests
cd packages/core && dart test

# The pipeline, no phone needed
cd packages/cli && dart run bin/kartha.dart route "take me to Cassis avoiding motorways"

# Android release APK (keys injected at build)
cd packages/app
flutter build apk --release --split-per-abi \
  --dart-define=TOMTOM_KEY=…  \
  --dart-define=OLLAMA_KEY=…  \
  --dart-define=VALHALLA_URL=https://valhalla1.openstreetmap.de
```

Without a TomTom key, routing falls back to a self-hosted Valhalla when one is reachable; without an
Ollama key, natural-language parsing is simply unavailable and the UI says so.

## Providers & terms

Kartha orchestrates third-party services, each under its own terms. Any deployment must comply with
them and show the required attributions. Kartha's Apache-2.0 license **does not** cover these
providers' data, marks, or APIs.

| Provider | Used for | Terms | Attribution |
| --- | --- | --- | --- |
| **OpenStreetMap** (via [OpenFreeMap](https://openfreemap.org)) | Vector base map | [ODbL](https://www.openstreetmap.org/copyright) | © OpenStreetMap contributors |
| **TomTom** | Routing, traffic, place search, optional base map | [Developer Terms](https://developer.tomtom.com/terms-and-conditions) — per-deployment key; **review the "competing service" and caching clauses** | © TomTom |
| **Open-Meteo** | Rain along the route | [Terms](https://open-meteo.com/en/terms) (CC-BY, keyless) | © Open-Meteo |
| **Ollama** | Intent parsing, briefing, answers | [Terms](https://ollama.com/) — per-deployment key | — |
| **Nominatim** (OSM) | Reverse geocoding | [Usage Policy](https://operations.osmfoundation.org/policies/nominatim/) (1 req/s, User-Agent) | © OpenStreetMap contributors |

Before any commercial use or wide distribution, have each provider's terms — TomTom in particular —
reviewed by counsel.

## The one deliberate proprietary dependency

`arriveBefore` — "I must be in Nice before 2 pm" — needs **predicted** traffic, not live: what the
roads will be like *during* the trip, not now. Valhalla can consume such profiles, but no open source
still produces them ([Open Traffic](https://github.com/opentraffic/otv2-platform) has been dormant
since 2017). Kartha therefore uses **TomTom** for this one capability, via
[`routing_tomtom`](packages/routing_tomtom). The data is not redistributable: each deployment brings
its own key, and the feature disables cleanly without one. Everything else works with no key at all.

## Roadmap — honest limits

Done: the Android app, the deterministic planner, the three-job LLM, EV charge planning, weather,
on-device preference learning, and the guidance UX above.

Not done yet:
- **iOS** — scaffolded, not built (needs a Mac to compile)
- **Community layer** — no crowdsourced reports (police, hazards, jams); traffic comes from TomTom,
  not from users. This is the biggest gap versus the incumbents and a server project in its own right.
- **Live availability** — parking full / charger broken / restaurant closed are not detected live
- **Toll pricing** — tolls are detected and labelled, but not priced (no cost data)

See [VISION.md](VISION.md) and [ROADMAP.md](ROADMAP.md).

## Principles

- **AI-native** — intent is the entry point, not a bolt-on
- **Open** — every brick is replaceable; no proprietary lock-in beyond the one documented above
- **Privacy-first** — local processing preferred; the model choice is constrained so the path to
  fully-local stays open
- **Extensible** — but the plugin API will be written only once two real implementations exist

## Contributing

Issues and pull requests are welcome. Please run `dart test` in `packages/core` and
`flutter analyze` before opening a PR, and keep the core free of Flutter and I/O imports.

## License

[Apache-2.0](LICENSE) — permissive, with an explicit patent grant suited to the intended ecosystem; a
copyleft license would work against it. Kartha is not affiliated with any mapping, routing, or model
provider named here.
