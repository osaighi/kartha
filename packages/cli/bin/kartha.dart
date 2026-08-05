/// `kartha route "<utterance>"` — the whole pipeline with no phone involved.
///
/// This is not a nicety. It is how the planner gets tested and demonstrated
/// without a device, and it is the fastest path to a contributor's first patch.
///
///   source ~/.kartha-secrets
///   dart run bin/kartha.dart route "emmène-moi à Cassis en évitant l'autoroute"
///
/// Valhalla is preferred because it is free and self-hosted; TomTom is reached
/// for only when the intent needs a capability Valhalla lacks — in practice, a
/// deadline.

import 'dart:io';

import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_llm_ollama/llm_ollama.dart';
import 'package:kartha_places_nominatim/places_nominatim.dart';
import 'package:kartha_routing_tomtom/routing_tomtom.dart';
import 'package:kartha_routing_valhalla/routing_valhalla.dart';

/// Stand-in for the user's saved places until a profile store exists.
const _saved = {
  'home': LatLng(43.2951, 5.3745), // Marseille, Vieux-Port
  'work': LatLng(43.5263, 5.4454), // Aix-en-Provence
};

Future<int> main(List<String> args) async {
  if (args.length < 2 || args.first != 'route') {
    stderr.writeln('usage: kartha route "<phrase>"');
    return 2;
  }
  final utterance = args.sublist(1).join(' ');

  final ollamaKey = Platform.environment['OLLAMA_API_KEY'];
  if (ollamaKey == null) {
    stderr.writeln('OLLAMA_API_KEY is not set — source ~/.kartha-secrets');
    return 2;
  }

  final parser = OllamaIntentParser(apiKey: ollamaKey);
  final nominatim = Nominatim();
  final valhalla = ValhallaRouting();
  final tomtomKey = Platform.environment['TOMTOM_API_KEY'];

  try {
    print('« $utterance »\n');

    // 1. Parse. The model fills a schema; it does not plan.
    final (intent, trace) = await parser.parse(utterance);
    print('intention   ${_describeIntent(intent)}');
    print('            ${trace.attempts} tentative(s)'
        '${trace.neededRepair ? ', JSON à réparer' : ''}');

    if (intent.reject) {
      print('\nCe n\'est pas une demande de navigation '
          '(${intent.rejectReason?.wire ?? "?"}).');
      return 0;
    }
    if (intent.destination == null) {
      print('\nAucune destination exprimée — cette phrase modifie un trajet '
          'en cours. Rien à planifier seul.');
      return 0;
    }
    if (intent.destination!.isUnspecified) {
      print('\nTrajet demandé sans point d\'arrivée. La sélection d\'une '
          'destination ouverte n\'est pas encore implémentée.');
      return 0;
    }

    // 2. Resolve. The planner never geocodes.
    final destination = await _resolve(intent.destination!, nominatim);
    if (destination == null) {
      print('\nDestination introuvable.');
      return 1;
    }
    print('destination ${destination.$2}');

    // 3. Plan.
    final ports = <RoutingPort>[
      valhalla,
      if (tomtomKey != null) TomTomRouting(apiKey: tomtomKey),
    ];
    if (tomtomKey == null) {
      print('            (pas de TOMTOM_API_KEY : les échéances seront refusées)');
    }

    final plan = await Planner(ports: ports).plan(
      intent: intent,
      origin: _saved['home']!,
      destination: destination.$1,
    );

    print('');
    _printPlan(plan);
    return plan.problem == null ? 0 : 1;
  } on IntentParseException catch (e) {
    stderr.writeln('analyse impossible : ${e.message}');
    for (final p in e.trace.problems.take(5)) {
      stderr.writeln('  - $p');
    }
    return 1;
  } finally {
    parser.close();
    nominatim.close();
    valhalla.close();
  }
}

Future<(LatLng, String)?> _resolve(Place place, Nominatim nominatim) async {
  if (place.kind == PlaceKind.saved) {
    final point = _saved[place.value];
    return point == null ? null : (point, '${place.value} (lieu enregistré)');
  }
  final query = place.kind == PlaceKind.category
      ? '${place.value} ${place.near ?? ''}'.trim()
      : place.value ?? '';
  if (query.isEmpty) return null;
  final hit = await nominatim.geocode(query, near: _saved['home']);
  return hit == null ? null : (hit.point, hit.displayName);
}

String _describeIntent(TripIntent intent) {
  final bits = <String>[
    if (intent.destination != null) 'vers ${intent.destination}',
    for (final h in intent.hard) h.toJson()['type'] as String,
    for (final s in intent.soft.entries) '${s.key.wire}=${s.value}',
    if (intent.stops.isNotEmpty) '${intent.stops.length} arrêt(s)',
  ];
  return bits.isEmpty ? '(vide)' : bits.join(', ');
}

void _printPlan(Plan plan) {
  if (plan.problem != null) {
    print('Aucun itinéraire : ${_describeProblem(plan.problem!)}');
    return;
  }

  print('${plan.routes.length} itinéraire(s) via ${plan.provider}'
      '${plan.singleCorridor ? "  — un seul corridor possible" : ""}');

  for (final (i, route) in plan.routes.indexed) {
    final c = route.candidate;
    final marker = i == 0 ? '→' : ' ';
    final band = c.uncertaintyBand;
    final time = band == null
        ? '${c.duration.inMinutes} min'
        : '${band.$1.inMinutes}–${band.$2.inMinutes} min';

    print('$marker ${(c.distanceMetres / 1000).toStringAsFixed(1)} km  '
        '$time  ${c.hasToll ? "péage" : "sans péage"}  '
        '[${c.label}]  score ${route.total.toStringAsFixed(2)}');

    if (route.breakdown.isNotEmpty) {
      final parts = route.breakdown.entries
          .map((e) => '${e.key.wire} ${e.value.toStringAsFixed(2)}');
      print('    ${parts.join('  ')}');
    }
    if (route.deadline != null) {
      final d = route.deadline!;
      print('    échéance ${_verdict(d.verdict)} — arrivée '
          '${_hhmm(d.optimisticArrival)}–${_hhmm(d.pessimisticArrival)}');
    }
  }

  // Spoken at calculation time, not on approach: it is the one moment where
  // everything is known and nothing is committed.
  final warning = warningFor(plan);
  if (warning != null && warning.worthSaying()) {
    final prompt = driverPrompt(warning);
    print('\n🔊 ${prompt.spoken}');
    print('');
    for (final choice in prompt.choices) {
      final delta = choice.option.estimatedArrivalDelta.inMinutes;
      print('   [ ${choice.button.padRight(12)} ]  '
          '${delta >= 0 ? "+" : ""}$delta min');
    }
    print('\n   (boutons à l\'écran, ou réponse à la voix)');
  }

  for (final entry in plan.unhonoured.entries) {
    print('\n! « ${entry.key.wire} » non appliqué : ${entry.value}');
  }
}

String _describeProblem(RoutingResult problem) => switch (problem) {
      CapabilityMissing(:final missing) =>
        'aucun fournisseur ne sait faire ${missing.map((c) => c.name).join(", ")}',
      NoRouteFound(:final reason) => 'aucun chemin trouvé ($reason)',
      RoutingFailed(:final message) => 'échec du fournisseur : $message',
      RoutesFound() => 'aucun',
    };

String _verdict(DeadlineVerdict v) => switch (v) {
      DeadlineVerdict.comfortable => 'tenable',
      DeadlineVerdict.risky => 'risquée',
      DeadlineVerdict.impossible => 'IMPOSSIBLE',
      DeadlineVerdict.notApplicable => '—',
    };

String _hhmm(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
