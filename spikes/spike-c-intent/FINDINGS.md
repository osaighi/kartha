# Spike C — findings

Run 2026-07-30 against Ollama Cloud, free tier. 51 French utterances, three models.
Raw data in `out-*.json` (schema v0) and `out-v1-*.json` (schema v1), method in [README.md](README.md).

**Headline: the models understand French fine. My schema was the bottleneck — fixing it took
`gemma4:31b` from 73% to 96%, and the missing structured-output support cost nothing.**

> **§1–6 below record the v0 run and its diagnosis. [§7](#7-schema-v1-the-fix-measured) is the
> outcome after fixing the schema.** The v0 sections are kept rather than rewritten, because the
> diagnosis is the reusable part — and because one of its predictions was wrong (§5).

---

## 1. Model comparison

| model | exact | with vocabulary | valid JSON | retries | format deviations | median | p90 |
|---|---:|---:|---:|---:|---:|---:|---:|
| **`gemma4:31b`** | 37/51 (73%) | **39/51 (76%)** | 51/51 | 0 | 0 | **999 ms** | 1 609 ms |
| `gpt-oss:120b` | 34/51 (67%) | 37/51 (73%) | 50/51 | 0 | 0 | 4 455 ms | 8 541 ms |
| `gpt-oss:20b` | 32/51 (63%) | 34/51 (67%) | 51/51 | 0 | 0 | 3 075 ms | 5 554 ms |

**Recommended default parser: `gemma4:31b`.** It is the most accurate *and* 4.5× faster than
`gpt-oss:120b` at essentially the same weight class (63 GB vs 65 GB). It also satisfies the
portability rule from [ARCHITECTURE.md §8](../../ARCHITECTURE.md) — open weights, self-hostable on a
single high-memory GPU, so the tier-2 path stays open without re-tuning prompts.

Free-tier note: `qwen3.5`, `deepseek-v4`, `glm-5.2`, `kimi-k3` and `mistral-large-3` all return
*"this model requires a subscription"*, so the comparison covers what this account can actually reach.
`nemotron-3-super`, `nemotron-3-nano:30b` and `minimax-m3` are reachable and untested.

## 2. The lack of structured outputs cost nothing

This was the main risk of the Ollama Cloud decision, and it did not materialise.

Across 153 requests: **zero retries, zero format deviations, zero schema-validation failures.** Every
model returned bare, valid, schema-conforming JSON on the first attempt, every time. Not one wrapped
its output in a markdown fence or prose, despite having no constrained decoding to force the issue.

The single non-result was a 180-second **network timeout** on `gpt-oss:120b`, unrelated to schema
handling.

So the schema-in-prompt → validate → retry design in
[ARCHITECTURE.md §3](../../ARCHITECTURE.md) is sound, and its expected cost is near zero on these
models. Two caveats worth keeping: this is a small, clean corpus, and the retry path is therefore
*untested in anger* — it should stay in the design as insurance rather than being optimised away.

One harness weakness this exposed: transient network errors currently break the attempt loop instead
of being retried, so a timeout is scored as a parse failure. Production's `LlmPort` must separate
**transport retries** from **validation retries** — different causes, different backoff.

## 3. Scale within a family buys surprisingly little

`gpt-oss:20b` → `gpt-oss:120b` is 6× the parameters for **+4 points** (63% → 67%), at 1.4× the median
latency. And a 31b model from a different family beat both.

For a task that is fundamentally schema-filling rather than reasoning, model *choice* matters far more
than model *size*. That is good news for the privacy roadmap: the tier-1 ambition does not require
frontier-scale weights, it requires the right small model. `gpt-oss:20b` at 14 GB reaching 67% — with
most of the gap attributable to schema defects rather than comprehension (§4) — makes on-device
parsing look plausible rather than aspirational.

## 4. The real bottleneck is the schema, not the models

Of the 12 cases `gemma4:31b` still misses after vocabulary normalisation, **10 trace to ambiguities my
schema never resolved** and only **2 are genuine comprehension failures**.

That puts real comprehension around **96%** (49/51) while schema-precision scores 76%.

### The genuine failures (2)

- `vision-battery` — *« J'ai seulement 20 % de batterie. »* → rejected as non-navigation. It is a
  navigation constraint, and rejecting it is wrong.
- `negation-trap` — *« Non, je ne veux pas éviter l'autoroute, prends-la. »* → rejected. Double
  negation defeated it. This case exists to be hard, and it succeeded.

### The schema defects (10) — each one actionable

1. **Two ways to say "no destination".** `destination: null` and `{"kind": "unspecified"}` mean the
   same thing, and the corpus and models each picked a different one (`scenic-coastal`). Pure defect;
   pick one and delete the other.
2. **No rule for stop versus destination.** *« Il faut que je m'arrête à une pharmacie ouverte »* has
   one POI and no other destination. Models made it the destination; the corpus wanted a stop. Both
   readings are defensible, which means the schema must state the rule — proposed: *a POI mentioned
   with no other destination becomes the destination* (`stop-pharmacy`, `vision-colis`).
3. **`vehicle_profile` has no enum.** The model answered `camping-car`, the corpus wanted `motorhome`
   (`compound-everything`). The field was specified as a free string — my omission.
4. **Proximity is modelled twice.** *« la plus proche »*, *« pas trop loin »* → models emitted
   `soft.short`, the corpus wanted a `nearby`/`nearest` filter. **The models are more right**: a soft
   distance weight is actionable by the planner, a filter string is not
   (`category-nearest-fuel`, `category-restaurant`).
5. **Filter syntax undefined.** `near:Vieux-Port` versus `Vieux-Port` (`category-parking`). Never
   specified, so any answer is arbitrary.
6. **Invented filter names.** The corpus expected `open_on_arrival` for *« avant la fermeture »* — a
   name that appears nowhere in the schema (`deadline-closing`).
7. **`saved` versus `category` is undecidable at parse time.** *« l'école »* could be a saved place or
   a POI class; the parser cannot know without the user's saved places (`stop-school-pickup`). The
   resolver, not the parser, should settle this.
8. **`reject-vague`** was flagged borderline in the corpus itself, and the models' reading
   (`unspecified` + scenic) is at least as good as mine.

**The schema needs a v1 before model choice matters much.** Several points of measured "model error"
are just my own under-specification, and every one of these defects would have produced a
correspondingly broken planner input in production.

## 5. Honest correction: my vocabulary hypothesis was mostly wrong

Seeing models answer `station-service` and `gas_station` where the corpus wanted `fuel`, I predicted a
controlled vocabulary would recover most of the gap. Built it (`vocab.json`), re-scored, and it
recovered **+2 to +3 cases per model** — real, but far less than the framing suggested.

The vocabulary is still needed in production, for a reason independent of scoring: downstream POI
lookup must map one category to one OSM tag, and `station-service` / `gas_station` / `fuel` cannot all
be that tag. But it was not the main cause of the low scores, and the deeper problem — structural
ambiguity, §4 — only became visible after the vocabulary explanation was tested and largely ruled out.

## 6. Accuracy by intent type

Where the difficulty actually sits (best model, raw scoring):

| strong | weak |
|---|---|
| simple destinations 5/5 · named places 3/3 · tolls, ZFE, highways 1/1 each · terse 2/2 · trip-status rejection 1/1 | POI categories 3/9 · stops 3/8 · filters 0/3 · deadlines 3/5 · time expressions 1/2 |

The pattern is consistent with §4: the boring majority — "take me to X", "avoid tolls" — is solved.
Everything involving **POIs, stops and filters** is weak, and that is exactly the region where the
schema is least specified. It is also, unfortunately, the region the product's differentiation
depends on: *« un café avec parking »* lives entirely in the weak column.

## 7. Schema v1: the fix, measured

The eight defects in §4 were resolved on their merits — not by copying what the models happened to
answer — and written into [schema.json](schema.json) plus six explicit rules in the system prompt.
The corpus was re-run unchanged in every other respect.

| model | v0 | v1 | Δ | of which goalposts / genuine |
|---|---:|---:|---:|---|
| **`gemma4:31b`** | 37/51 (73%) | **49/51 (96%)** | **+12** | +5 / **+7**, no regressions |
| `gpt-oss:120b` | 34/51 (67%) | 42/51 (82%) | +8 | +4 / +6, −2 regressions |
| `gpt-oss:20b` | 32/51 (63%) | 39/51 (76%) | +7 | +3 / +5, −1 regression |

The 14 GB model now scores **76%** — above where the 63 GB model sat before the schema was fixed.
Writing the rules down was worth more than 4× the weights, which strengthens §3's conclusion and makes
on-device parsing (privacy tier 1) look like an engineering problem rather than a research one.

### Honest accounting: half the gain is mine to claim, half is not

Six corpus expectations changed as a consequence of the schema decisions, so part of the improvement
is me moving the goalposts. Splitting it for `gemma4:31b`:

| source | Δ | cases |
|---|---:|---|
| changed expectations (goalposts moved) | +5 | `vision-colis`, `stop-school-pickup`, `category-restaurant`, `category-nearest-fuel`, `category-parking` |
| **genuine gain** — same expectation, better parse | **+7** | `vision-battery`, `negation-trap`, `depart-delay`, `scenic-coastal`, `stop-fuel`, `stop-pharmacy`, `compound-everything` |
| regressions | 0 | — |

So roughly **half the headline gain is real** and half is definitional. The genuine half is the
interesting one: `negation-trap` — *« Non, je ne veux pas éviter l'autoroute, prends-la. »* — was one
of the two true comprehension failures in v0, and an explicit rule fixed it. Clear instructions
recovered what looked like a model limitation.

The v0 prediction that most of the gap was mine (§"Not answered") turned out **right this time**, at
about half rather than most.

### v1 introduced a defect of its own

Writing *"`avoid_*` — omit the value entirely"* in the schema made **all three models** drop the zone
name from `avoid_zfe`, turning *« évite la ZFE de Marseille »* into an unscoped constraint. A case
that passed in v0 broke in v1, on every model simultaneously.

It was caught only by diffing against the v0 run — a single-run view would have shown 90% and looked
like unambiguous progress. `avoid_zfe` carries a zone name; the other `avoid_*` do not. Fixed, and
`gemma4` went 46 → 49.

**Keep the previous run.** Schema edits have non-local effects, and "all three models regressed on the
same case" is a signal no amount of staring at the new numbers would produce.

### Run-to-run variance is real at temperature 0

`gpt-oss:120b` scored 43/51 then 42/51 across two runs whose only difference was the `avoid_zfe`
wording — a change that should have *helped* it. It also lost `simple-work` and `vision-belle-route`
between runs, cases unrelated to the edit.

**Roughly ±2 cases (±4 points) of run-to-run noise**, despite `temperature: 0`. Consequences:

- The `gemma4` vs `gpt-oss:120b` gap (49 vs 42) is comfortably outside the noise; the ranking holds.
- Any future 1–2 case difference means nothing without repeated runs.
- Regression-testing the corpus in CI needs either a tolerance band or several runs per model — a
  strict threshold would flap.

### What `gemma4:31b` still misses (2 of 51)

Both are judgement calls rather than errors:

- `deadline-closing` — *« arriver au supermarché avant la fermeture »*: got the destination right,
  omitted the `open_on_arrival` filter, added `short: 1.0`. Defensible.
- `reject-vague` — *« quelque part de sympa »*: correctly `unspecified`, but did not infer
  `scenic: 0.8`. That inference was mine, and it is arguable.

At this level the corpus has stopped discriminating. Further progress needs harder utterances, not a
better model.

## What this changes

| Document | Change |
|---|---|
| [ARCHITECTURE.md §3](../../ARCHITECTURE.md) | `TripIntent` needs a v1 resolving the 8 defects above before implementation. Proximity becomes a soft weight, not a filter. |
| [ARCHITECTURE.md §3](../../ARCHITECTURE.md) | `LlmPort` must separate transport retries from validation retries. |
| [ARCHITECTURE.md §8](../../ARCHITECTURE.md) | On-device parsing looks plausible: a 14 GB model reaches 67% with most of the gap being schema defects, and model choice beats model size. |
| [ROADMAP.md Phase 0](../../ROADMAP.md) | Spike C done. Default parser: `gemma4:31b`. |
| [ROADMAP.md Phase 2](../../ROADMAP.md) | Schema v1 is a prerequisite for the intent-depth work, and POI/stop/filter handling is the weakest area — budget accordingly. |

## Not answered here

- ~~**Schema v1 re-run.**~~ **Done — see §7.** 73% → 96% for `gemma4:31b`, about half genuine.
- **A harder corpus.** At 49/51 with both remaining misses being judgement calls, this corpus no
  longer discriminates between good models. The next version needs multi-turn context
  (*« et ajoute un arrêt café »*), regional speech, ASR-style noise, and utterances that should
  produce *infeasible* rather than wrong answers.
- **Repeated runs.** ±2 cases of noise at temperature 0 (§7) means every number here is ±4 points.
  Three runs per model would make the small differences meaningful; only the large ones are safe now.
- **Subscription-tier models.** `qwen3.5:397b`, `deepseek-v4-pro` and `mistral-large-3:675b` are gated
  on this account, so the ceiling is unmeasured.
- **A frontier baseline.** No `ANTHROPIC_API_KEY` was available, so "76% versus what?" is still open.
  Worth one run to know whether the remaining errors are model-fixable at all.
- **Prompt sensitivity.** One prompt, one temperature (0), no few-shot variation beyond the three
  inline examples. The gap between models may narrow or widen under a better prompt.
- **Cost.** Free tier bills GPU-time, not tokens, and the run stayed inside it. Per-request cost at
  production volume is unknown.
