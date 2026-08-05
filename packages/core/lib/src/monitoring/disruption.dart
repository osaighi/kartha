/// Reacting to something going wrong mid-trip.
///
/// Everything else in this package is planning-time: an intent arrives, a plan
/// comes out. This is the other axis — a trip is already running and the world
/// changed. It needs three things the planner does not: a *baseline* to call
/// conditions unusual against, the *location of the problem on our own
/// geometry*, and a notion of *when it is still possible to act*.
library;

import '../routing/routing_port.dart';

/// Why the driver is being interrupted.
///
/// The trigger is deliberately **not** absolute delay. A motorway at 18:00 is
/// always slow; warning about that is crying wolf, and a driver who is
/// interrupted for normal conditions stops listening — which is the failure
/// that matters, because it also disarms the warning that counts.
///
/// The trigger is the gap between live and *typical for this road at this
/// hour*, which is exactly the pair TomTom returns together
/// (`liveTrafficIncidentsTravelTimeInSeconds` against
/// `historicTrafficTravelTimeInSeconds`).
class Disruption {
  const Disruption({
    required this.excessDelay,
    required this.incidents,
    required this.options,
    this.lastDecisionPoint,
  });

  /// How much worse than typical, not how slow in absolute terms.
  final Duration excessDelay;

  final List<RouteIncident> incidents;

  /// What the driver can do about it, best first.
  final List<DisruptionOption> options;

  /// The last point on the route from which any alternative still exists,
  /// as an index into the route geometry.
  ///
  /// This is what governs *when* to speak. An accident at the motorway exit
  /// before home cannot be avoided by warning 500 m ahead — by then the only
  /// options are "carry on" and "carry on". The last useful moment is the
  /// preceding junction, which may be many kilometres upstream.
  final int? lastDecisionPoint;

  bool get hasAlternative => options.any((o) => o is! KeepRoute);
}

/// One course of action.
sealed class DisruptionOption {
  const DisruptionOption(this.estimatedArrivalDelta);

  /// Change in arrival time against the original plan. Negative is earlier.
  final Duration estimatedArrivalDelta;
}

/// Carry on. Always offered, and correct more often than a GPS eager to
/// reroute will admit: a five-minute queue beats a twenty-minute detour.
class KeepRoute extends DisruptionOption {
  const KeepRoute(super.estimatedArrivalDelta);
}

/// A fresh route from here, with the incident area excluded. Robust, and
/// usually the long way round.
class FullDetour extends DisruptionOption {
  const FullDetour(super.estimatedArrivalDelta, this.route);
  final RouteCandidate route;
}

/// Leave the route, pass the incident, rejoin immediately after.
///
/// The option most navigation apps do not offer, and usually the one a local
/// driver would actually take. It is computable precisely because the incident
/// is located on our own geometry: route from here to the rejoin point just
/// past [RouteIncident.toIndex], excluding the incident, then splice the
/// original geometry back on.
class LocalBypass extends DisruptionOption {
  const LocalBypass(
    super.estimatedArrivalDelta, {
    required this.bypass,
    required this.rejoinIndex,
  });

  /// The detour leg only, from the current position to the rejoin point.
  final RouteCandidate bypass;

  /// Where it rejoins the original route.
  final int rejoinIndex;
}

/// Builds the exclusion area and rejoin point for a local bypass.
///
/// The exclusion is a small box around the incident. Valhalla caps an
/// `exclude_polygons` ring at 10 km circumference — the limit that made real
/// ZFE support impossible in Spike B — but for a single incident a ~1 km box
/// is well inside it. The constraint that blocked one feature is harmless here.
class BypassGeometry {
  const BypassGeometry({
    required this.exclusion,
    required this.rejoin,
    required this.rejoinIndex,
  });

  /// Closed ring, in [LatLng], enclosing the incident.
  final List<LatLng> exclusion;

  /// Point on the original route to come back to.
  final LatLng rejoin;
  final int rejoinIndex;

  /// [marginMetres] pushes the rejoin point past the incident so the route
  /// does not immediately re-enter it.
  static BypassGeometry? forIncident(
    RouteIncident incident,
    List<LatLng> geometry, {
    double boxHalfSideMetres = 250,
    double marginMetres = 400,
  }) {
    if (geometry.length < 2) return null;
    final end = incident.toIndex.clamp(0, geometry.length - 1);

    // Walk forward from the incident until the margin is covered.
    var index = end;
    var walked = 0.0;
    while (index + 1 < geometry.length && walked < marginMetres) {
      walked += _metres(geometry[index], geometry[index + 1]);
      index++;
    }
    if (index >= geometry.length - 1) return null; // incident at the very end

    final start = incident.fromIndex.clamp(0, geometry.length - 1);
    final centre = geometry[((start + end) / 2).floor()];
    final dLat = boxHalfSideMetres / 111132.0;
    final dLng =
        boxHalfSideMetres /
        (111320.0 * _cos(centre.lat * 3.1415926535897932 / 180));

    return BypassGeometry(
      exclusion: [
        LatLng(centre.lat - dLat, centre.lng - dLng),
        LatLng(centre.lat - dLat, centre.lng + dLng),
        LatLng(centre.lat + dLat, centre.lng + dLng),
        LatLng(centre.lat + dLat, centre.lng - dLng),
        LatLng(centre.lat - dLat, centre.lng - dLng),
      ],
      rejoin: geometry[index],
      rejoinIndex: index,
    );
  }
}

double _cos(double radians) {
  // Small local implementation to keep this file free of a math import in the
  // public surface; accuracy well beyond what a 250 m box needs.
  var term = 1.0, sum = 1.0;
  for (var n = 1; n <= 6; n++) {
    term *= -radians * radians / ((2 * n - 1) * (2 * n));
    sum += term;
  }
  return sum;
}

double _metres(LatLng a, LatLng b) {
  final dLat = (b.lat - a.lat) * 111132.0;
  final dLng =
      (b.lng - a.lng) * 111320.0 * _cos(a.lat * 3.1415926535897932 / 180);
  return _sqrt(dLat * dLat + dLng * dLng);
}

double _sqrt(double x) {
  if (x <= 0) return 0;
  var g = x;
  for (var i = 0; i < 20; i++) {
    g = 0.5 * (g + x / g);
  }
  return g;
}

/// Decides whether the driver should be interrupted at all.
class DisruptionDetector {
  const DisruptionDetector({
    this.excessDelayThreshold = const Duration(minutes: 5),
    this.blockingAlwaysInterrupts = true,
  });

  /// How much worse than typical before it is worth speaking.
  final Duration excessDelayThreshold;

  /// A closure or a standstill interrupts regardless of the delay figure,
  /// because the delay estimate for "the road is shut" is not trustworthy.
  final bool blockingAlwaysInterrupts;

  /// Returns null when conditions are within normal for the time of day.
  ///
  /// [current] must carry both a live estimate and a historical one, which in
  /// practice means it came from a provider that reports them — the same
  /// requirement `avoid_traffic` scoring has.
  Duration? excessOver(RouteCandidate current) {
    final typical = current.durationHistoricTraffic;
    if (typical == null) return null;
    final excess = current.duration - typical;
    return excess.isNegative ? Duration.zero : excess;
  }

  bool shouldInterrupt(RouteCandidate current, List<RouteIncident> incidents) {
    if (blockingAlwaysInterrupts && incidents.any((i) => i.isBlocking)) {
      return true;
    }
    final excess = excessOver(current);
    return excess != null && excess >= excessDelayThreshold;
  }
}
