/// What to say when the route is computed.
///
/// The moment the route is calculated is the right moment to speak, even when
/// the driver is already moving: it is the one instant where all the
/// information exists at once and no decision has yet been committed. Waiting
/// until the junction approaches trades a calm choice for a rushed one.
///
/// So a warning is part of the *plan*, not a monitoring event. Monitoring
/// (`TripMonitor`) then handles only what appears after departure.
library;

import '../guidance/eta.dart';
import '../planning/planner.dart';
import '../routing/routing_port.dart';
import 'disruption.dart';

/// A warning attached to a computed route, with the choices it implies.
class RouteWarning {
  const RouteWarning({
    required this.incidents,
    required this.options,
    required this.chosen,
  });

  /// What is wrong with the route that was chosen.
  final List<RouteIncident> incidents;

  /// What the driver can do, best first. Always includes [KeepRoute].
  final List<DisruptionOption> options;

  /// The route these options are relative to.
  final RouteCandidate chosen;

  Duration get totalDelay =>
      incidents.fold(Duration.zero, (sum, i) => sum + i.delay);

  bool get hasBlocking => incidents.any((i) => i.isBlocking);

  /// Whether this is worth interrupting for at all.
  ///
  /// Roadworks costing forty seconds are not news. The threshold is on the
  /// delay actually attributed to the incident, not on the trip being slow.
  bool worthSaying({Duration threshold = const Duration(minutes: 3)}) =>
      hasBlocking || totalDelay >= threshold;
}

/// Build the warning for a freshly computed [plan].
///
/// Returns null when the chosen route is clean. The alternatives are taken
/// from the plan's own candidates — they were already computed, so offering
/// "the big detour" costs nothing extra.
RouteWarning? warningFor(Plan plan) {
  final best = plan.best;
  if (best == null) return null;

  final incidents = best.candidate.incidents;
  if (incidents.isEmpty) return null;

  final chosen = best.candidate;
  final options = <DisruptionOption>[
    // Carrying on is a real answer and is listed first on purpose: a
    // four-minute queue beats a twenty-minute detour, and a GPS that reroutes
    // by reflex teaches drivers to distrust it.
    KeepRoute(chosen.incidents.fold(Duration.zero, (sum, i) => sum + i.delay)),
  ];

  // The big detour: any other candidate that does not carry these incidents.
  final clean =
      plan.routes
          .map((r) => r.candidate)
          .where((c) => c != chosen && c.incidents.isEmpty)
          .toList()
        ..sort((a, b) => a.duration.compareTo(b.duration));

  if (clean.isNotEmpty) {
    options.add(
      FullDetour(clean.first.duration - chosen.duration, clean.first),
    );
  }

  // The local bypass is only *proposed* here; computing it needs a routing
  // call with the incident excluded, which the caller makes if the driver
  // picks it. Listing it without the figure would be inventing one.
  return RouteWarning(incidents: incidents, options: options, chosen: chosen);
}

/// A choice offered to the driver, in the three forms it needs to exist in.
///
/// The same choice must be *sayable* in a couple of words, *readable* on a
/// button large enough to hit without aiming, and *recognisable* when spoken
/// back. Keeping them together stops the three drifting apart.
class DriverChoice {
  const DriverChoice({
    required this.option,
    required this.spoken,
    required this.button,
    required this.utterances,
  });

  final DisruptionOption option;

  /// What the voice says. Two or three words: it is heard once, at speed,
  /// alongside two others.
  final String spoken;

  /// What the button says. Room for one more word than [spoken].
  final String button;

  /// What the driver might say back. Matched loosely — a driver answering a
  /// question does not repeat the prompt verbatim.
  final Set<String> utterances;

  bool matches(String heard) {
    final said = heard.toLowerCase().trim();
    return utterances.any((u) => said.contains(u));
  }
}

/// The full prompt: one short announcement, then the choices.
class DriverPrompt {
  const DriverPrompt({required this.announcement, required this.choices});

  /// Stated before the options, and kept to one clause. The detail goes on
  /// screen; the ear gets the fact and the cost.
  final String announcement;

  final List<DriverChoice> choices;

  /// What the voice actually speaks: the fact, then the options as a question.
  String get spoken =>
      '$announcement ${choices.map((c) => c.spoken).join(', ')} ?';

  /// The choice matching what the driver said, or null if nothing matched —
  /// in which case the buttons are still on screen and nothing has been
  /// decided. Guessing here would send someone down the wrong road.
  DriverChoice? interpret(String heard) {
    for (final choice in choices) {
      if (choice.matches(heard)) return choice;
    }
    return null;
  }
}

/// Build the spoken prompt for a warning.
///
/// [localBypassAvailable] is passed in rather than inferred: computing the
/// bypass costs a routing request, so the caller decides whether it has been
/// established. Offering a choice we cannot honour would be worse than not
/// offering it.
DriverPrompt driverPrompt(
  RouteWarning warning, {
  bool localBypassAvailable = false,
  double? metresAhead,
  bool metric = true,
}) {
  final incident = warning.incidents.first;
  final what = switch (incident.kind) {
    IncidentKind.accident => 'Accident',
    IncidentKind.roadWorks => 'Travaux',
    IncidentKind.closure => 'Route coupée',
    IncidentKind.congestion => 'Bouchon',
    IncidentKind.weather => 'Météo difficile',
    IncidentKind.other => 'Incident',
  };

  final minutes = warning.totalDelay.inMinutes;
  final cost = warning.hasBlocking
      ? 'circulation bloquée'
      : '$minutes minute${minutes > 1 ? 's' : ''} de retard';

  final choices = <DriverChoice>[
    DriverChoice(
      option: warning.options.whereType<KeepRoute>().first,
      spoken: 'on continue',
      button: 'Continuer',
      utterances: {'continue', 'continuer', 'quand même', 'tant pis', 'oui'},
    ),
  ];

  if (localBypassAvailable) {
    choices.add(
      DriverChoice(
        option:
            warning.options.whereType<LocalBypass>().firstOrNull ??
            warning.options.first,
        spoken: 'on contourne',
        button: 'Contourner',
        utterances: {'contourne', 'contourner', 'autour', 'éviter'},
      ),
    );
  }

  final detour = warning.options.whereType<FullDetour>().firstOrNull;
  if (detour != null) {
    choices.add(
      DriverChoice(
        option: detour,
        spoken: 'ou grand détour',
        button: 'Grand détour',
        utterances: {'détour', 'detour', 'autre route', 'change'},
      ),
    );
  }

  // How far ahead, when the caller knows. "Accident, 12 minutes de retard"
  // tells the driver what it costs but not when they must decide; "dans 8 km"
  // is the difference between a warning and something they can act on.
  //
  // TripMonitor can find the last junction where a bypass is still possible,
  // which would be better still, but it costs several routing probes per
  // incident — too much to spend before a driver is allowed to leave, on a
  // shared routing server. Distance is free and answers most of the question.
  final where = metresAhead == null
      ? ''
      : ' dans ${formatDistance(metresAhead, metric: metric)}';

  return DriverPrompt(
    announcement: '$what sur votre trajet$where, $cost.',
    choices: choices,
  );
}
