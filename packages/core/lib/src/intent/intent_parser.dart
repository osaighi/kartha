/// Utterance in, validated [TripIntent] out.
///
/// The port must not assume the provider can enforce a schema. Ollama Cloud —
/// the default provider — does not support structured outputs, so the contract
/// is schema-in-prompt, parse, validate with our own validator, bounded retry.
///
/// Spike C measured that retry cost at **zero**: across 153 requests on three
/// models, every response was bare, valid, conforming JSON first time. The
/// retry path stays as insurance, not as a hot path.
library;

import 'dart:convert';

import 'trip_intent.dart';
import 'validation.dart';

/// The six rules that took `gemma4:31b` from 73% to 96% on the golden corpus.
/// Kept beside the schema they describe, so the two cannot drift apart.
String intentSystemPromptAt(DateTime now) =>
    '''
Repère temporel: nous sommes le ${now.toIso8601String().split('T').first}, il est ${now.hour.toString().padLeft(2, '0')}:${now.minute.toString().padLeft(2, '0')}.
''' +
    r'''
Tu es un analyseur d'intentions pour un GPS. Tu convertis une phrase en français en un objet JSON TripIntent.

Tu ne calcules JAMAIS d'itinéraire. Tu n'inventes JAMAIS de coordonnées. Tu extrais uniquement ce que la phrase exprime.

Réponds UNIQUEMENT avec l'objet JSON, sans texte avant ou après, sans bloc markdown.

Les règles qui décident presque tout:

1. DESTINATION — trois états distincts:
   - `null` : la phrase ne demande pas de trajet, elle modifie les préférences ou contraintes du trajet courant. « Prends la route côtière. »
   - `{"kind": "unspecified"}` : la phrase demande un trajet sans nommer de point d'arrivée. « Fais-moi découvrir une belle route. »
   - sinon : une destination est nommée ou décrite.

2. ARRÊT ou DESTINATION — un lieu va dans `stops` UNIQUEMENT si la phrase le marque comme étant sur le chemin : « passe par », « sur la route », « en chemin », « arrête-toi à », « avant de rentrer ». Sans ce marqueur, un lieu seul est la DESTINATION.

3. PROXIMITÉ — « la plus proche », « pas trop loin » sont des préférences: `soft.short`, JAMAIS un filtre.

4. CATÉGORIES — jeton anglais parmi: fuel, ev_charger, cafe, restaurant, supermarket, pharmacy, parking, parcel_locker, school, hotel, toilets, bakery, hospital, atm. Un ancrage spatial va dans `near`.

5. LIEUX ENREGISTRÉS — `kind: "saved"` ne vaut que pour "home" et "work". Tout le reste qui n'est pas un nom propre est une `category`.

6. QUAND — « demain matin », « ce soir », « dans une heure » se résolvent en instant absolu avec `depart_after` au format "AAAA-MM-JJTHH:MM", en te servant du repère temporel donné plus haut. Par défaut: matin = 08:00, midi = 12:00, après-midi = 14:00, soir = 19:00.

7. ARRÊT DATÉ — « une halte à midi » utilise `at` (autour de cette heure), PAS `before` (avant cette heure). Ce n'est pas la même chose et un seul des deux doit être présent.

8. REJET — `reject: true` seulement si la phrase ne parle pas de trajet du tout (météo, musique, annulation, question sur le trajet en cours). Une phrase sur l'état du véhicule — batterie, carburant, fatigue — n'est PAS un rejet: c'est une contrainte.

Champs: reject (bool), reject_reason (not_navigation|trip_status_query|cancel|null), origin, destination, stops[], hard[], soft{}.
Contraintes `hard` valides: arrive_before ("HH:MM"), depart_after ("HH:MM", "+Nmin", ou "AAAA-MM-JJTHH:MM"), avoid_tolls, avoid_highways, avoid_ferries, avoid_zfe (avec le nom de la zone), vehicle_profile (car|truck|motorcycle|bicycle|pedestrian|motorhome|bus|scooter), battery_pct (0-100), max_range_km.
Préférences `soft` valides, pondérées 0..1: scenic, low_stress, night, fuel_economy, avoid_traffic, fast, short. Omets les clés à zéro.
Champs d'un arrêt: kind, value, filters, near, dwell_min, before ("HH:MM", échéance), at ("HH:MM", heure visée).
Filtres valides: parking, open_now, open_on_arrival, ev_charger, drive_through, wheelchair, cheap, italian, chinese, japanese, french, vegetarian, halal, kosher.

Exemples:
"Ramène-moi à la maison." -> {"reject": false, "origin": null, "destination": {"kind": "saved", "value": "home"}, "stops": [], "hard": [], "soft": {}}
"Va à Lyon sans péage." -> {"reject": false, "origin": null, "destination": {"kind": "named", "value": "Lyon"}, "stops": [], "hard": [{"type": "avoid_tolls"}], "soft": {}}
"Trouve la boulangerie la plus proche." -> {"reject": false, "origin": null, "destination": {"kind": "category", "value": "bakery"}, "stops": [], "hard": [], "soft": {"short": 1.0}}
"Je pars aux 2 Alpes demain matin, halte à midi dans un restaurant sur le trajet." -> {"reject": false, "origin": null, "destination": {"kind": "named", "value": "Les 2 Alpes"}, "stops": [{"kind": "category", "value": "restaurant", "at": "12:00"}], "hard": [{"type": "depart_after", "value": "AAAA-MM-JJT08:00"}], "soft": {}}
"Mets de la musique." -> {"reject": true, "reject_reason": "not_navigation", "origin": null, "destination": null, "stops": [], "hard": [], "soft": {}}
''';

/// System prompt for the spoken trip briefing.
///
/// Grounded hard: the facts are handed in, and the model may only rephrase
/// them. The whole value is that it sounds like a person and stays true, so
/// the two failure modes to forbid are inventing a fact and burying the one
/// that matters.
const String _briefingSystem = '''
Tu es le copilote d'un conducteur qui vient de démarrer un trajet. On te donne
les FAITS du trajet. Résume-les à voix haute en UNE ou DEUX phrases courtes,
en français, sur un ton posé et naturel, comme un copilote humain.

Règles absolues:
- N'utilise QUE les faits fournis. N'invente aucun lieu, aucune météo, aucun
  chiffre, aucun incident qui ne soit pas listé.
- Commence par l'état général de la circulation (fluide, quelques
  ralentissements, saturée) tel qu'indiqué.
- Si un contournement plus rapide est fourni, propose-le et dis le gain.
- Nomme les lieux des incidents uniquement s'ils sont donnés.
- Termine par l'heure ou la durée d'arrivée si elle est fournie.
- Pas de liste, pas de puces, pas d'emoji: une phrase parlée.

Réponds UNIQUEMENT par la phrase, sans guillemets ni préfixe.
''';

/// System prompt for answering a driver's question mid-trip.
///
/// Same grounding contract as the briefing: the facts are handed in and the
/// model may only reason over them. It answers in one or two spoken sentences,
/// and when the facts do not contain the answer it says so rather than
/// inventing one — a confident wrong ETA or saving is worse than "I don't know"
/// at the wheel.
const String _assistantSystem = '''
Tu es le copilote d'un conducteur EN COURS DE TRAJET. On te donne les FAITS du
trajet, puis la QUESTION du conducteur. Réponds en UNE ou DEUX phrases courtes,
en français parlé, sur un ton posé.

Règles absolues:
- N'utilise QUE les faits fournis. N'invente aucun chiffre, lieu, heure,
  distance ni incident qui ne soit pas listé.
- Si les faits ne suffisent pas à répondre, dis-le simplement, par exemple
  « Je n'ai pas cette information. »
- Pour une question de type « est-ce que j'arrive avant HH:MM ? », compare
  l'heure d'arrivée prévue (un fait) à l'heure demandée et réponds oui ou non
  avec l'heure prévue.
- Pas de liste, pas de puces, pas d'emoji: une réponse parlée et directe.

Réponds UNIQUEMENT par la réponse, sans guillemets ni préfixe.
''';

/// What a parse attempt cost, so the retry rate stays measurable in production
/// rather than being assumed to match the spike.
class ParseTrace {
  ParseTrace();
  int attempts = 0;
  bool neededRepair = false;
  final List<String> problems = [];
}

class IntentParseException implements Exception {
  IntentParseException(this.message, this.trace);
  final String message;
  final ParseTrace trace;
  @override
  String toString() => 'IntentParseException: $message';
}

/// A model that turns French into a [TripIntent].
abstract class IntentParser {
  /// Raw completion for a system+user pair. The only thing adapters implement.
  Future<String> complete(String system, String user);

  int get maxRetries => 2;

  /// A one-sentence spoken trip briefing from a block of plain facts.
  ///
  /// This is the second thing the model does, distinct from parsing: it phrases
  /// a summary a copilot would give as you pull away — "trafic fluide, un
  /// ralentissement vers Antibes, arrivée dans quarante minutes". It is given
  /// the facts and told to use only those: no invented town, no invented
  /// weather, no number it was not handed. The caller keeps a plain-template
  /// fallback, because a briefing that never arrives is worse than a flat one.
  Future<String> brief(String facts) => complete(_briefingSystem, facts);

  /// Answer a driver's spoken question from the trip facts.
  ///
  /// The third thing the model does: not parsing a command nor summarising the
  /// start, but reasoning over the live trip state to answer "will I make it by
  /// six?", "why here?", "how much am I saving?". Grounded on the facts handed
  /// in; told to admit when they do not contain the answer.
  Future<String> answer(String facts, String question) =>
      complete(_assistantSystem, '$facts\n\nQUESTION: $question');

  Future<(TripIntent, ParseTrace)> parse(String utterance) async {
    final trace = ParseTrace();
    var user = utterance;

    for (var attempt = 0; attempt <= maxRetries; attempt++) {
      trace.attempts = attempt + 1;
      final raw = await complete(intentSystemPromptAt(DateTime.now()), user);

      final (json, repaired) = extractJson(raw);
      trace.neededRepair |= repaired;
      if (json == null) {
        trace.problems.add('réponse non-JSON');
        user =
            '$utterance\n\nTa réponse précédente n\'était pas du JSON '
            'valide. Renvoie UNIQUEMENT l\'objet JSON.';
        continue;
      }

      final intent = TripIntent.fromJson(json);
      final problems = validate(intent);
      if (problems.isEmpty) return (intent, trace);

      trace.problems.addAll(problems.map((p) => p.toString()));
      user =
          '$utterance\n\nTa réponse précédente était invalide:\n'
          '${problems.map((p) => '- $p').join('\n')}\n'
          'Corrige et renvoie UNIQUEMENT l\'objet JSON.';
    }

    throw IntentParseException(
      'no valid TripIntent after ${trace.attempts} attempts',
      trace,
    );
  }
}

/// Pulls a JSON object out of a model response.
///
/// Returns whether recovery was needed. A markdown fence counts as a deviation
/// even though it parses: the prompt forbids it, and how often a model ignores
/// that is worth knowing when there is no constrained decoding to enforce it.
(Map<String, dynamic>?, bool) extractJson(String text) {
  var body = text.trim();
  var deviated = false;

  final fence = RegExp(
    r'```(?:json)?\s*(.*?)```',
    dotAll: true,
  ).firstMatch(body);
  if (fence != null) {
    body = fence.group(1)!.trim();
    deviated = true;
  }

  try {
    return (jsonDecode(body) as Map<String, dynamic>, deviated);
  } on FormatException {
    // Fall through to brace scanning.
  }

  final start = body.indexOf('{');
  if (start < 0) return (null, true);
  var depth = 0;
  for (var i = start; i < body.length; i++) {
    if (body[i] == '{') depth++;
    if (body[i] == '}') depth--;
    if (depth == 0) {
      try {
        return (
          jsonDecode(body.substring(start, i + 1)) as Map<String, dynamic>,
          true,
        );
      } on FormatException {
        return (null, true);
      }
    }
  }
  return (null, true);
}
