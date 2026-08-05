#!/usr/bin/env python3
"""Spike C: measure French intent → TripIntent parsing accuracy.

Ollama Cloud does not support structured outputs, so the schema is enforced the
way LlmPort will have to enforce it in production: schema in the prompt, parse,
validate with our own validator, retry on failure. The retry rate is therefore
not incidental — it is one of the numbers this spike exists to produce.

    export OLLAMA_API_KEY=...
    python3 parse_intents.py --provider ollama --model qwen3.5:122b
    python3 parse_intents.py --provider anthropic --model claude-sonnet-5

    python3 parse_intents.py --provider ollama --model gpt-oss:120b --out gptoss.json

Stdlib only, matching Spike B.
"""

import argparse
import json
import os
import re
import sys
import time
import unicodedata
import urllib.error
import urllib.request

HERE = os.path.dirname(os.path.abspath(__file__))
MAX_RETRIES = 2

# The project's parser, chosen in Spike C: most accurate of the models tested,
# 4.5x faster than the runner-up at the same weight class, and Apache-2.0 open
# weights so it can move down the privacy tiers unchanged.
DEFAULT_MODEL = "gemma4:31b"

SYSTEM = """Tu es un analyseur d'intentions pour un GPS. Tu convertis une phrase en français en un objet JSON TripIntent.

Tu ne calcules JAMAIS d'itinéraire. Tu n'inventes JAMAIS de coordonnées. Tu extrais uniquement ce que la phrase exprime.

Règles:
- Réponds UNIQUEMENT avec l'objet JSON, sans texte avant ou après, sans bloc markdown.
- `hard` = contraintes qui rendent un trajet infaisable (heure limite, pas de péage, type de véhicule, batterie).
- `soft` = préférences pondérées entre 0 et 1 (scenic, low_stress, night, fuel_economy, avoid_traffic, fast, short). Omets les clés à zéro.

Les six règles qui décident presque tout:

1. DESTINATION — trois états distincts:
   - `null` : la phrase ne demande pas de trajet, elle modifie les préférences ou contraintes du trajet courant. « Prends la route côtière. », « Je préfère rouler de nuit. »
   - `{"kind": "unspecified"}` : la phrase demande un trajet sans nommer de point d'arrivée. « Fais-moi découvrir une belle route. »
   - sinon : une destination est nommée ou décrite.

2. ARRÊT ou DESTINATION — un lieu va dans `stops` UNIQUEMENT si la phrase le marque comme étant sur le chemin : « passe par », « sur la route », « en chemin », « arrête-toi à », « avant de rentrer ». Sans ce marqueur, un lieu seul est la DESTINATION, même si la phrase ressemble à une course à faire.
   « Je dois récupérer un colis. » -> destination. « Passe par une station-service. » -> stop.

3. PROXIMITÉ — « la plus proche », « pas trop loin » sont des préférences: `soft.short`, JAMAIS un filtre.

4. CATÉGORIES — utilise le jeton anglais: « station-service » -> "fuel", « borne de recharge » -> "ev_charger", « supermarché » -> "supermarket". Un ancrage spatial va dans `near`: « un parking près du Vieux-Port » -> value "parking", near "Vieux-Port".

5. LIEUX ENREGISTRÉS — `kind: "saved"` ne vaut que pour "home" et "work". Tout le reste qui n'est pas un nom propre est une `category`. Tu ne peux pas savoir si « l'école » est un lieu enregistré de l'utilisateur.

6. REJET — `reject: true` seulement si la phrase ne parle pas de trajet du tout (météo, musique, annulation, question sur le trajet en cours). Une phrase sur l'état du véhicule — batterie, carburant, fatigue — n'est PAS un rejet: c'est une contrainte.

Schéma JSON à respecter:
%s

Exemples:
"Ramène-moi à la maison." -> {"reject": false, "origin": null, "destination": {"kind": "saved", "value": "home"}, "stops": [], "hard": [], "soft": {}}
"Va à Lyon sans péage." -> {"reject": false, "origin": null, "destination": {"kind": "named", "value": "Lyon"}, "stops": [], "hard": [{"type": "avoid_tolls"}], "soft": {}}
"Passe par une pharmacie ouverte." -> {"reject": false, "origin": null, "destination": null, "stops": [{"kind": "category", "value": "pharmacy", "filters": ["open_now"]}], "hard": [], "soft": {}}
"Trouve la boulangerie la plus proche." -> {"reject": false, "origin": null, "destination": {"kind": "category", "value": "bakery"}, "stops": [], "hard": [], "soft": {"short": 1.0}}
"Mets de la musique." -> {"reject": true, "reject_reason": "not_navigation", "origin": null, "destination": null, "stops": [], "hard": [], "soft": {}}
"""

VALID_HARD = {
    "arrive_before", "depart_after", "avoid_tolls", "avoid_highways",
    "avoid_ferries", "avoid_zfe", "vehicle_profile", "battery_pct", "max_range_km",
}
VALID_SOFT = {"scenic", "low_stress", "night", "fuel_economy", "avoid_traffic", "fast", "short"}
VALID_KIND = {"current", "saved", "named", "category", "unspecified"}

# v1 closes the open vocabularies that v0 left to the model's imagination.
# The validator enforces them, so a model answering "gas_station" is told so and
# retries — the resulting retry rate is itself a result worth having.
VALID_CATEGORY = {
    "fuel", "ev_charger", "cafe", "restaurant", "supermarket", "pharmacy", "parking",
    "parcel_locker", "school", "hotel", "toilets", "bakery", "hospital", "atm",
}
VALID_FILTER = {
    "parking", "open_now", "open_on_arrival", "ev_charger", "drive_through", "wheelchair",
    "cheap", "italian", "chinese", "japanese", "french", "vegetarian", "halal", "kosher",
}
VALID_PROFILE = {
    "car", "truck", "motorcycle", "bicycle", "pedestrian", "motorhome", "bus", "scooter",
}
VALID_SAVED = {"home", "work"}


# --------------------------------------------------------------------------
# validation — stands in for the Dart validator LlmPort will own
# --------------------------------------------------------------------------

def validate(obj):
    """Return a list of human-readable problems; empty means valid.

    The messages are fed back to the model on retry, so they are written to be
    actionable rather than terse.
    """
    problems = []
    if not isinstance(obj, dict):
        return ["la réponse n'est pas un objet JSON"]
    if not isinstance(obj.get("reject"), bool):
        problems.append("`reject` doit être un booléen")
    for key in ("stops", "hard"):
        if not isinstance(obj.get(key), list):
            problems.append(f"`{key}` doit être une liste")
    if not isinstance(obj.get("soft", {}), dict):
        problems.append("`soft` doit être un objet")

    places = [(f, obj.get(f)) for f in ("origin", "destination")]
    places += [(f"stops[{i}]", s) for i, s in enumerate(obj.get("stops") or [])
               if isinstance(obj.get("stops"), list)]
    for field, place in places:
        if place is None:
            continue
        if not isinstance(place, dict):
            problems.append(f"`{field}` doit être null ou un objet")
            continue
        kind = place.get("kind")
        if kind not in VALID_KIND:
            problems.append(f"`{field}.kind` = {kind!r} n'est pas valide ({sorted(VALID_KIND)})")
        value = place.get("value")
        if kind == "category" and value not in VALID_CATEGORY:
            problems.append(
                f"`{field}.value` = {value!r} n'est pas une catégorie valide. "
                f"Utilise le jeton anglais parmi: {sorted(VALID_CATEGORY)}")
        if kind == "saved" and value not in VALID_SAVED:
            problems.append(
                f"`{field}.value` = {value!r}: kind=\"saved\" ne vaut que pour "
                f"{sorted(VALID_SAVED)}. Sinon utilise kind=\"category\".")
        for filt in place.get("filters") or []:
            if filt not in VALID_FILTER:
                problems.append(
                    f"`{field}.filters` contient {filt!r}, inconnu. Filtres valides: "
                    f"{sorted(VALID_FILTER)}. La proximité va dans soft.short, pas ici.")

    for constraint in obj.get("hard", []) if isinstance(obj.get("hard"), list) else []:
        if not isinstance(constraint, dict) or constraint.get("type") not in VALID_HARD:
            problems.append(f"contrainte hard invalide: {constraint!r} (types valides: {sorted(VALID_HARD)})")
            continue
        if constraint["type"] == "vehicle_profile" and constraint.get("value") not in VALID_PROFILE:
            problems.append(
                f"`vehicle_profile` = {constraint.get('value')!r} n'est pas valide. "
                f"Profils: {sorted(VALID_PROFILE)} (« camping-car » => \"motorhome\").")

    soft = obj.get("soft", {})
    if isinstance(soft, dict):
        for key, weight in soft.items():
            if key not in VALID_SOFT:
                problems.append(f"`soft.{key}` inconnu (clés valides: {sorted(VALID_SOFT)})")
            elif not isinstance(weight, (int, float)) or not 0 <= weight <= 1:
                problems.append(f"`soft.{key}` doit être un nombre entre 0 et 1")
    return problems


def extract_json(text):
    """Pull a JSON object out of a model response.

    Cloud models without constrained decoding wrap JSON in prose or fences often
    enough that tolerating it is realistic; how often is itself measured.
    """
    text = text.strip()
    deviated = False
    fence = re.search(r"```(?:json)?\s*(.*?)```", text, re.S)
    if fence:
        # The prompt says "sans bloc markdown", so a fence is a deviation even
        # though it parses fine. With no constrained decoding available, how
        # often the model ignores that instruction is part of the measurement.
        text = fence.group(1).strip()
        deviated = True
    try:
        return json.loads(text), deviated
    except json.JSONDecodeError:
        pass
    start, depth = text.find("{"), 0
    if start < 0:
        return None, True
    for i in range(start, len(text)):
        depth += (text[i] == "{") - (text[i] == "}")
        if depth == 0:
            try:
                return json.loads(text[start:i + 1]), True
            except json.JSONDecodeError:
                return None, True
    return None, True


# --------------------------------------------------------------------------
# providers
# --------------------------------------------------------------------------

def post(url, body, headers, timeout=180):
    request = urllib.request.Request(
        url, data=json.dumps(body).encode(),
        headers={"Content-Type": "application/json", **headers},
    )
    with urllib.request.urlopen(request, timeout=timeout) as response:
        return json.load(response)


def call_ollama(model, system, user):
    key = os.environ.get("OLLAMA_API_KEY")
    if not key:
        sys.exit("OLLAMA_API_KEY is not set")
    payload = post(
        "https://ollama.com/api/chat",
        {
            "model": model,
            "messages": [{"role": "system", "content": system},
                         {"role": "user", "content": user}],
            "stream": False,
            "options": {"temperature": 0},
        },
        {"Authorization": f"Bearer {key}"},
    )
    return payload["message"]["content"]


def call_anthropic(model, system, user):
    key = os.environ.get("ANTHROPIC_API_KEY")
    if not key:
        sys.exit("ANTHROPIC_API_KEY is not set")
    payload = post(
        "https://api.anthropic.com/v1/messages",
        {
            "model": model,
            "max_tokens": 1024,
            "temperature": 0,
            "system": system,
            "messages": [{"role": "user", "content": user}],
        },
        {"x-api-key": key, "anthropic-version": "2023-06-01"},
    )
    return "".join(b.get("text", "") for b in payload["content"])


PROVIDERS = {"ollama": call_ollama, "anthropic": call_anthropic}


def parse_one(provider, model, schema_text, utterance):
    """One utterance → (intent | None, stats). Retries on invalid output."""
    system = SYSTEM % schema_text
    user = utterance
    stats = {"attempts": 0, "repaired_json": False, "problems": []}
    started = time.monotonic()

    for attempt in range(MAX_RETRIES + 1):
        stats["attempts"] = attempt + 1
        try:
            raw = PROVIDERS[provider](model, system, user)
        except urllib.error.HTTPError as exc:
            stats["problems"].append(f"HTTP {exc.code}: {exc.read().decode(errors='replace')[:200]}")
            break
        except Exception as exc:                              # noqa: BLE001
            stats["problems"].append(f"{type(exc).__name__}: {exc}")
            break

        obj, repaired = extract_json(raw)
        stats["repaired_json"] |= repaired
        if obj is None:
            stats["problems"].append("réponse non-JSON")
            user = f"{utterance}\n\nTa réponse précédente n'était pas du JSON valide. Renvoie UNIQUEMENT l'objet JSON."
            continue
        problems = validate(obj)
        if not problems:
            stats["ms"] = round((time.monotonic() - started) * 1000)
            return obj, stats
        stats["problems"].extend(problems)
        user = (f"{utterance}\n\nTa réponse précédente était invalide:\n- "
                + "\n- ".join(problems) + "\nCorrige et renvoie UNIQUEMENT l'objet JSON.")

    stats["ms"] = round((time.monotonic() - started) * 1000)
    return None, stats


# --------------------------------------------------------------------------
# scoring
# --------------------------------------------------------------------------

def norm(text):
    if text is None:
        return None
    text = unicodedata.normalize("NFKD", str(text).strip().lower())
    text = "".join(c for c in text if not unicodedata.combining(c))
    return re.sub(r"[^a-z0-9]+", " ", text).strip()


def place_eq(a, b):
    if a is None or b is None:
        return a is None and b is None
    if a.get("kind") != b.get("kind"):
        return False
    if norm(a.get("value")) != norm(b.get("value")):
        return False
    if norm(a.get("near")) != norm(b.get("near")):
        return False
    return {norm(f) for f in a.get("filters") or []} == {norm(f) for f in b.get("filters") or []}


def hard_key(c):
    return (c.get("type"), norm(c.get("value")) if c.get("value") is not None else None)


def stop_key(s):
    return (s.get("kind"), norm(s.get("value")))


def score(expected, actual):
    """Per-field correctness. Returns dict of field -> bool."""
    if actual is None:
        return {f: False for f in ("reject", "destination", "origin", "stops", "hard", "soft")}

    fields = {}
    fields["reject"] = bool(expected.get("reject")) == bool(actual.get("reject"))
    if expected.get("reject") and fields["reject"]:
        # For a rejected utterance the other fields are not meaningful; only the
        # reason is, and only when the corpus states one.
        if expected.get("reject_reason"):
            fields["reject_reason"] = expected.get("reject_reason") == actual.get("reject_reason")
        return fields

    fields["destination"] = place_eq(expected.get("destination"), actual.get("destination"))
    fields["origin"] = place_eq(expected.get("origin"), actual.get("origin"))
    fields["stops"] = (sorted(map(stop_key, expected.get("stops", [])))
                       == sorted(map(stop_key, actual.get("stops", []) or [])))
    fields["hard"] = (sorted(map(hard_key, expected.get("hard", [])))
                      == sorted(map(hard_key, actual.get("hard", []) or [])))

    exp_soft, act_soft = expected.get("soft", {}) or {}, actual.get("soft", {}) or {}
    # Weights are judgement calls, so only the *set* of preferences must match;
    # magnitude is checked loosely.
    fields["soft"] = set(exp_soft) == set(act_soft) and all(
        abs(exp_soft[k] - float(act_soft.get(k, 0))) <= 0.5 for k in exp_soft)
    return fields


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--provider", default="ollama", choices=sorted(PROVIDERS))
    parser.add_argument("--model", default=DEFAULT_MODEL)
    parser.add_argument("--corpus", default=os.path.join(HERE, "corpus.json"))
    parser.add_argument("--schema", default=os.path.join(HERE, "schema.json"))
    parser.add_argument("--only", help="restrict to one case id")
    parser.add_argument("--out", default=None)
    args = parser.parse_args()

    with open(args.corpus) as fh:
        corpus = json.load(fh)
    with open(args.schema) as fh:
        schema_text = json.dumps(json.load(fh), ensure_ascii=False, indent=2)
    if args.only:
        corpus = [c for c in corpus if c["id"] == args.only]

    results, totals = [], {"exact": 0, "valid": 0, "retried": 0, "repaired": 0}
    field_totals = {}

    for case in corpus:
        intent, stats = parse_one(args.provider, args.model, schema_text, case["utterance"])
        fields = score(case["expect"], intent)
        exact = all(fields.values())
        totals["exact"] += exact
        totals["valid"] += intent is not None
        totals["retried"] += stats["attempts"] > 1
        totals["repaired"] += stats["repaired_json"]
        for field, ok in fields.items():
            bucket = field_totals.setdefault(field, [0, 0])
            bucket[0] += ok
            bucket[1] += 1

        results.append({"id": case["id"], "tags": case.get("tags", []),
                        "utterance": case["utterance"], "expected": case["expect"],
                        "actual": intent, "fields": fields, "exact": exact, "stats": stats})
        mark = "OK " if exact else "MISS"
        wrong = "" if exact else "  wrong: " + ",".join(f for f, ok in fields.items() if not ok)
        print(f"{mark} {case['id']:26s} {stats['attempts']}x {stats.get('ms', 0):6d} ms{wrong}",
              file=sys.stderr)

    n = len(corpus)
    print(f"\n=== {args.provider}:{args.model}  n={n}", file=sys.stderr)
    print(f"exact match : {totals['exact']}/{n} ({100*totals['exact']/n:.0f}%)", file=sys.stderr)
    print(f"valid JSON  : {totals['valid']}/{n}   retried: {totals['retried']}   "
          f"needed repair: {totals['repaired']}", file=sys.stderr)
    for field, (ok, tot) in sorted(field_totals.items()):
        print(f"  {field:14s} {ok}/{tot} ({100*ok/tot:.0f}%)", file=sys.stderr)

    out = {"provider": args.provider, "model": args.model, "n": n,
           "totals": totals, "fields": field_totals, "results": results}
    with open(args.out, "w") if args.out else sys.stdout as fh:
        json.dump(out, fh, ensure_ascii=False, indent=2)


if __name__ == "__main__":
    main()
