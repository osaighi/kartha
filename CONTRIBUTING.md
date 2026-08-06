# Contributing to Kartha

Thanks for your interest in Kartha. This guide covers how to build, the conventions that keep the
codebase coherent, and what to check before opening a pull request.

## Ground rules

- **Keep the core pure.** [`packages/core`](packages/core) must not import Flutter or do any I/O —
  everything external arrives through a port (`RoutingPort`, `PlacesPort`, `WeatherPort`,
  `IntentParser`). This is what lets the app, the CLI and Android Auto share one planner.
- **The model interprets, it does not plan.** The LLM only parses intent, briefs, and answers — always
  grounded on facts the caller assembles. Routing, scoring, EV and ETA stay deterministic and testable.
- **Never commit secrets.** API keys are injected at build via `--dart-define` or entered in the app.
  `.kartha-secrets`, `*.env`, and build artifacts are git-ignored; keep it that way.
- **Respect provider terms.** Any change touching a provider must keep its attribution and stay within
  its terms (see the "Providers & terms" section of the [README](README.md)).

## Getting set up

Requirements: Flutter (stable channel), JDK 21, Android SDK.

```bash
# Fetch dependencies for a package
cd packages/core && dart pub get

# Run the domain tests
dart test

# Run the pipeline without a device
cd ../cli && dart run bin/kartha.dart route "take me home avoiding tolls"
```

To build the app, see the **Build & run** section of the README.

## Before you open a PR

Run both, from the package you changed:

```bash
dart test          # in packages/core (and any package with tests)
flutter analyze    # in packages/app
```

- **Zero analyzer issues.** Warnings are treated as breakage.
- **Tests for behaviour, not implementation.** New planner/guidance logic needs a test that would fail
  without it. The 51-utterance corpus in `core` is the parser's regression suite.
- **Match the surrounding style.** Comment density, naming and idiom should read like the file you are
  editing. Comments explain *why*, not *what*.
- **No third-party brand names** in code, comments, or docs.

## Commits and pull requests

- Write imperative, present-tense commit subjects that state the effect ("Detect tolls…", not
  "fixed bug"). Explain the *why* in the body when it isn't obvious.
- Keep a PR to one coherent change. Describe what it does, how you verified it, and any limitation you
  are aware of — honesty about a known gap is worth more than a silent one.
- Link the issue it addresses, if any.

## Reporting issues

Include what you did, what you expected, what happened, and — for guidance/UX issues — a screenshot
and the device/Android version. For a wrong route or ETA, the origin/destination and the time help a
lot.

## License of contributions

By contributing, you agree that your contributions are licensed under the project's
[Apache-2.0](LICENSE) license.
