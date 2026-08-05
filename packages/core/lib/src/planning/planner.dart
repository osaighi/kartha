/// Intent in, plan out.
///
/// The pipeline from ARCHITECTURE.md §3, minus the parts the model does:
///
///   TripIntent -> pick a provider -> generate candidates -> score -> verdict
///
/// Everything here is deterministic. No model is consulted, which is what makes
/// route quality testable without one in the loop.
library;

import '../intent/trip_intent.dart';
import '../intent/vocabulary.dart';
import '../routing/deadline.dart';
import '../routing/routing_port.dart';
import 'scorers.dart';

/// A candidate with its scoring breakdown, so "why this route?" is answered by
/// arithmetic rather than by asking a model to rationalise itself.
class ScoredRoute {
  const ScoredRoute({
    required this.candidate,
    required this.total,
    required this.breakdown,
    this.deadline,
  });

  final RouteCandidate candidate;

  /// Weighted sum of the honoured preferences, 0..1.
  final double total;

  /// Per-preference score, only for preferences that could be computed.
  final Map<SoftPreference, double> breakdown;

  final DeadlineAssessment? deadline;

  bool get feasible => deadline?.feasible ?? true;
}

/// The outcome of planning.
class Plan {
  const Plan({
    required this.routes,
    required this.provider,
    this.unhonoured = const {},
    this.singleCorridor = false,
    this.problem,
  });

  /// Best first. Empty when [problem] is set.
  final List<ScoredRoute> routes;

  /// Which adapter produced these, for the explanation and the logs.
  final String provider;

  /// Preferences the user expressed that could not be applied, with the
  /// reason. Never silently dropped.
  final Map<SoftPreference, String> unhonoured;

  /// True when every candidate is essentially the same road. Some geographies
  /// have one sensible route — Spike B's Digne → Barcelonnette returned zero
  /// alternatives — and offering a choice between near-identical options is
  /// worse than offering none.
  final bool singleCorridor;

  /// Set when no plan could be produced.
  final RoutingResult? problem;

  ScoredRoute? get best => routes.isEmpty ? null : routes.first;

  /// The same plan with the route at [index] promoted to best.
  ///
  /// Exists so callers do not rebuild a Plan field by field. The app did, and
  /// silently dropped [singleCorridor] — harmless today because only the CLI
  /// reads it, and exactly the shape of the copy-constructor that once dropped
  /// the manoeuvre list and left the driver with a route and no instructions.
  /// A field added here later reaches every caller for free.
  Plan promoting(int index) {
    if (index < 0 || index >= routes.length) return this;
    return Plan(
      routes: [
        routes[index],
        for (final (i, r) in routes.indexed)
          if (i != index) r,
      ],
      provider: provider,
      unhonoured: unhonoured,
      singleCorridor: singleCorridor,
      problem: problem,
    );
  }

  bool get feasible => best?.feasible ?? false;
}

/// Builds candidate requests and ranks the results.
class Planner {
  const Planner({required this.ports, this.scorers = defaultScorers, this.now});

  /// Available providers, in preference order for equal capability. Put the
  /// free self-hosted one first: the paid provider should only be reached for
  /// when the intent actually needs it.
  final List<RoutingPort> ports;

  final List<Scorer> scorers;

  /// Injectable clock, so tests are not time-dependent.
  final DateTime Function()? now;

  DateTime get _now => (now ?? DateTime.now)();

  /// Plan a trip. [origin] and [destination] are already resolved to
  /// coordinates by the caller — the planner never geocodes.
  Future<Plan> plan({
    required TripIntent intent,
    required LatLng origin,
    required LatLng destination,
    List<LatLng> via = const [],
    DateTime? departAt,
    DateTime? arriveBy,
    int? heading,
  }) async {
    final deadline = _deadlineOf(intent);
    // A deadline is asked as `departAt = now`, not `arriveAt = deadline`.
    //
    // These answer different questions. `arriveAt` asks "when must I leave?"
    // and returns a trip computed for traffic at the deadline; `departAt` asks
    // "leaving now, do I make it?", which is what « je dois être à X avant Y »
    // means when the user is standing at the origin. Mixing them produced a
    // plan that reported an arrival two hours from now against a deadline
    // tonight — the route and the assessment describing different trips.
    //
    // `arriveBy` remains in the port for the "when should I leave" feature,
    // which is a separate thing to build.
    final base = RouteRequest(
      origin: origin,
      destination: destination,
      via: via,
      profile: _profileOf(intent),
      avoidTolls: intent.hard.any((h) => h is AvoidTolls),
      avoidHighways: intent.hard.any((h) => h is AvoidHighways),
      // arriveBy is the "plan a trip" screen asking "to arrive at X, when do I
      // leave?". It is mutually exclusive with departAt at the provider, so it
      // wins and suppresses the deadline-derived departAt when set. Otherwise
      // an explicit departAt is the future-hour what-if, and a deadline is
      // asked as "leaving now, do I make it?" (departAt = now).
      arriveBy: arriveBy,
      departAt: arriveBy != null
          ? null
          : departAt ?? (deadline == null ? null : _now),
      heading: heading,
      alternates: 2,
    );

    final port = _selectPort(base);
    if (port == null) {
      final missing = ports.isEmpty
          ? <RoutingCapability>{}
          : base.required.difference(
              ports.map((p) => p.capabilities).reduce((a, b) => a.union(b)),
            );
      return Plan(
        routes: const [],
        provider: 'none',
        problem: CapabilityMissing(missing),
      );
    }

    // Spike B: `alternates` is the best value per request — a genuinely
    // different route on 9 of 10 trips — and beyond a handful of targeted
    // option sets, most combinations collapse onto the same road.
    final variants = <(String, RouteRequest)>[
      ('default', base),
      if (!base.avoidTolls) ('sans péage', _copy(base, avoidTolls: true)),
      if (!base.avoidHighways)
        ('sans autoroute', _copy(base, avoidHighways: true)),
    ];

    final candidates = <RouteCandidate>[];
    RoutingResult? lastProblem;
    for (final (label, request) in variants) {
      final result = await port.route(request);
      switch (result) {
        case RoutesFound(candidates: final found):
          for (final c in found) {
            candidates.add(_relabel(c, '$label/${c.label ?? 'route'}'));
          }
        case final other:
          lastProblem = other;
      }
    }

    if (candidates.isEmpty) {
      return Plan(
        routes: const [],
        provider: port.name,
        problem: lastProblem ?? const NoRouteFound('no candidates produced'),
      );
    }

    final deduped = _dedupe(candidates);
    final unhonoured = <SoftPreference, String>{};
    final scored = _score(deduped, intent, unhonoured);

    if (intent.soft.containsKey(SoftPreference.night)) {
      unhonoured[SoftPreference.night] =
          'a preference over departure time, not over routes — surfaced as a '
          'suggestion to leave later rather than as a route choice';
    }

    final ranked = [...scored]
      ..sort((a, b) {
        // Feasibility first: a faster route that misses the deadline is not a
        // better answer, it is the wrong answer.
        if (a.feasible != b.feasible) return a.feasible ? -1 : 1;
        return b.total.compareTo(a.total);
      });

    return Plan(
      routes: ranked,
      provider: port.name,
      unhonoured: unhonoured,
      singleCorridor: deduped.length == 1 && candidates.length > 1,
    );
  }

  List<ScoredRoute> _score(
    List<RouteCandidate> candidates,
    TripIntent intent,
    Map<SoftPreference, String> unhonoured,
  ) {
    final weights = intent.soft.isEmpty
        // With no stated preference, "reasonable" means fast. Stated rather
        // than implied, because the engine's default is not the fastest route.
        ? {SoftPreference.fast: 1.0}
        : intent.soft;

    final deadline = _deadlineOf(intent);
    final departure = _now;

    return [
      for (final candidate in candidates)
        () {
          final breakdown = <SoftPreference, double>{};
          var weighted = 0.0;
          var totalWeight = 0.0;

          for (final entry in weights.entries) {
            final scorer = scorers
                .where((s) => s.preference == entry.key)
                .firstOrNull;
            if (scorer == null) {
              unhonoured.putIfAbsent(
                entry.key,
                () => 'no scorer implements this preference',
              );
              continue;
            }
            final value = scorer.score(candidate, candidates);
            if (value == null) {
              unhonoured.putIfAbsent(
                entry.key,
                () => scorer.unavailableBecause,
              );
              continue;
            }
            breakdown[entry.key] = value;
            weighted += value * entry.value;
            totalWeight += entry.value;
          }

          return ScoredRoute(
            candidate: candidate,
            total: totalWeight > 0 ? weighted / totalWeight : 0.0,
            breakdown: breakdown,
            deadline: deadline == null
                ? null
                : assessDeadline(
                    candidate: candidate,
                    departure: departure,
                    deadline: deadline,
                  ),
          );
        }(),
    ];
  }

  /// The first port that can satisfy everything the request needs.
  RoutingPort? _selectPort(RouteRequest request) {
    for (final port in ports) {
      if (request.required.difference(port.capabilities).isEmpty) return port;
    }
    return null;
  }

  /// Drop candidates that are the same road. Two routes within 2% on both
  /// distance and duration are not a choice.
  List<RouteCandidate> _dedupe(List<RouteCandidate> candidates) {
    final kept = <RouteCandidate>[];
    for (final c in candidates) {
      final duplicate = kept.any(
        (k) =>
            (k.distanceMetres - c.distanceMetres).abs() /
                    k.distanceMetres.clamp(1, double.infinity) <
                0.02 &&
            (k.duration.inSeconds - c.duration.inSeconds).abs() /
                    k.duration.inSeconds.clamp(1, 1 << 31) <
                0.02,
      );
      if (!duplicate) kept.add(c);
    }
    return kept;
  }

  DateTime? _deadlineOf(TripIntent intent) {
    for (final h in intent.hard) {
      if (h is ArriveBefore) {
        final parts = h.time.split(':');
        if (parts.length != 2) continue;
        final hour = int.tryParse(parts[0]);
        final minute = int.tryParse(parts[1]);
        if (hour == null || minute == null) continue;
        final base = _now;
        var when = DateTime(base.year, base.month, base.day, hour, minute);
        // A deadline already past today means tomorrow.
        if (when.isBefore(base)) when = when.add(const Duration(days: 1));
        return when;
      }
    }
    return null;
  }

  VehicleProfile _profileOf(TripIntent intent) {
    for (final h in intent.hard) {
      if (h is VehicleProfileConstraint) return h.profile;
    }
    return VehicleProfile.car;
  }

  static RouteRequest _copy(
    RouteRequest r, {
    bool? avoidTolls,
    bool? avoidHighways,
  }) => RouteRequest(
    origin: r.origin,
    destination: r.destination,
    via: r.via,
    profile: r.profile,
    avoidTolls: avoidTolls ?? r.avoidTolls,
    avoidHighways: avoidHighways ?? r.avoidHighways,
    departAt: r.departAt,
    arriveBy: r.arriveBy,
    alternates: r.alternates,
    // Both dropped here before — the same incomplete-copy shape that once lost
    // the manoeuvres. excludeAreas silently disabled the toll/highway-free
    // variant's bypass, and heading would not have reached the alternatives.
    excludeAreas: r.excludeAreas,
    heading: r.heading,
  );

  /// Re-label a candidate, carrying **everything** else across.
  ///
  /// This dropped `incidents` and `maneuvers` on the floor, which silently
  /// killed both turn-by-turn and the incident warning in the app while every
  /// unit test still passed — the fake ports in those tests produced neither.
  /// Copy-constructors that enumerate fields rot exactly like this whenever a
  /// field is added elsewhere.
  static RouteCandidate _relabel(RouteCandidate c, String label) =>
      RouteCandidate(
        distanceMetres: c.distanceMetres,
        duration: c.duration,
        geometry: c.geometry,
        durationNoTraffic: c.durationNoTraffic,
        durationHistoricTraffic: c.durationHistoricTraffic,
        hasToll: c.hasToll,
        hasHighway: c.hasHighway,
        hasFerry: c.hasFerry,
        label: label,
        incidents: c.incidents,
        maneuvers: c.maneuvers,
        speedLimits: c.speedLimits,
        laneSections: c.laneSections,
        raw: c.raw,
      );
}
