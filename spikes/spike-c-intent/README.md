# Spike C — French intent parsing

Phase 0 spike from [ROADMAP.md](../../ROADMAP.md). Measures how reliably a model turns a French
utterance into a validated `TripIntent` — the wedge feature of the whole product
([ARCHITECTURE.md §3](../../ARCHITECTURE.md)).

**Status: ready to run, blocked on `OLLAMA_API_KEY`.** Corpus, schema, harness and scorer are written
and self-tested offline.

## Why the harness looks like this

The provider decision is **Ollama Cloud**, and Ollama Cloud
[does not support structured outputs](https://docs.ollama.com/capabilities/structured-outputs) —
"Ollama's Cloud currently does not support structured outputs." Tool calling on cloud models is
undocumented either way.

So the schema cannot be enforced by the provider. The harness enforces it the way `LlmPort` will have
to in production: **schema in the prompt → parse → validate with our own validator → retry with the
validation errors fed back**, up to two retries.

That makes the retry rate a first-class result, not an implementation detail. It is the measurable
cost of the provider decision, and it feeds directly into latency and quota budgets.

## Running

```bash
export OLLAMA_API_KEY=...
python3 parse_intents.py --out out-gemma4-31b.json          # defaults to gemma4:31b

# comparisons
python3 parse_intents.py --model gpt-oss:120b --out out-gpt-oss-120b.json
python3 parse_intents.py --provider anthropic --model claude-sonnet-5 --out out-sonnet.json
```

Progress goes to stderr, the full result JSON to `--out` (or stdout). Stdlib only, no venv.

**The default is `gemma4:31b`** — decided in [FINDINGS.md](FINDINGS.md) §1. Any replacement must clear
the same bar: open weights we could also self-host, so the tier-1 privacy path stays open
([ARCHITECTURE.md §8](../../ARCHITECTURE.md)). A hosted-only model such as
`gemini-3-flash-preview` on the same catalogue must not become the default.

Re-running the comparison is one command per model, so pinning a default costs nothing in
reversibility.

## The corpus

51 utterances in [corpus.json](corpus.json), each with an expected `TripIntent`. Coverage:

| Group | Cases | What it probes |
|---|---:|---|
| simple | 5 | the boring majority — a destination and nothing else |
| vision examples | 8 | every utterance quoted in [VISION.md](../../VISION.md), verbatim |
| hard constraints | 11 | tolls, highways, ZFE, vehicle profile, deadlines, departure time |
| EV | 3 | battery percentage, charge stops, arrival state of charge |
| stops | 5 | category stops, dwell time, per-stop deadlines, ordering |
| underspecified | 4 | "un café avec parking" — no coordinates exist at parse time |
| soft preferences | 6 | scenic, low-stress, economical, fastest, shortest |
| negation | 3 | including a trap: *"je ne veux pas éviter l'autoroute"* |
| colloquial | 3 | "on rentre", "je suis à la bourre", "les gosses" |
| compound | 2 | several constraints of different kinds in one sentence |
| reject | 5 | weather, music, cancel, "c'est encore loin ?", and one deliberately borderline |

The reject group matters more than its size suggests: a parser that never rejects will cheerfully
route you somewhere in response to *"quel temps fait-il ?"*.

`reject-vague` ("emmène-moi quelque part de sympa") is marked borderline on purpose — it is arguably
`destination: unspecified` with a scenic preference. Disagreement there is a finding about the schema,
not necessarily a model error.

## Scoring

Per-field, not all-or-nothing, because the failure modes differ in cost:

- `reject` — and `reject_reason` where the corpus states one
- `destination`, `origin` — kind, value and filters, compared accent- and case-insensitively
- `stops` — as an unordered multiset of (kind, value)
- `hard` — as an unordered set of (type, value)
- `soft` — the *set* of preferences must match exactly; weights only within ±0.5, since the exact
  magnitude is a judgement call and holding a model to it would measure agreement with my taste
  rather than comprehension

`exact` means every field correct. Also recorded per case: attempts used, whether the JSON needed
recovery from prose or a markdown fence, and latency.

## Harness self-tests

Run before trusting any number, since Spike B's first result set was invalidated by a scorer bug:

```
corpus size: 51 · ids unique: True
self-consistency (expect vs expect): PASS   # expectations score 100% against themselves
corpus validates:                    PASS   # every expectation passes our own validator
detects wrong destination:           PASS
detects null answer:                 PASS
accent/case tolerant:                PASS
extract fenced/prose/bare JSON:      PASS
```

Reproduce with the snippet in the commit message, or by importing `parse_intents` and calling
`score()` / `validate()` directly.
