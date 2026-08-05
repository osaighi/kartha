/// Watching a trip that is already under way.
///
/// The hard part is not finding the alternatives — it is knowing **when to
/// speak**. An accident at the motorway exit before home cannot be avoided by
/// warning 500 m ahead: by then the three options are "carry on", "carry on"
/// and "carry on". The last useful moment is the preceding junction, which may
/// be ten kilometres upstream and several minutes earlier.
///
/// So this class works backwards. It finds the furthest-downstream point from
/// which an alternative still exists, and speaks early enough that the driver
/// can hear it, think, and answer before that point arrives.
library;

import '../routing/routing_port.dart';
import 'disruption.dart';

/// A point on the route where the driver still has a choice.
class DecisionPoint {
  const DecisionPoint({
    required this.index,
    required this.position,
    required this.bypass,
  });

  /// Index into the active route's geometry.
  final int index;
  final LatLng position;

  /// The alternative available from here.
  final RouteCandidate bypass;
}

/// The moment to speak, and how much room is left.
class Announcement {
  const Announcement({
    required this.decisionPoint,
    required this.distanceToDecision,
    required this.timeToDecision,
    required this.overdue,
  });

  final DecisionPoint? decisionPoint;
  final double distanceToDecision;
  final Duration timeToDecision;

  /// True when the decision point is already behind us. The honest message is
  /// then "there is an accident ahead and no way round it", not a menu.
  final bool overdue;
}

class TripMonitor {
  const TripMonitor({
    this.detector = const DisruptionDetector(),
    this.leadTime = const Duration(seconds: 90),
    this.probeDistancesMetres = const [15000, 8000, 4000, 2000, 800],
  });

  final DisruptionDetector detector;

  /// How much warning the driver gets before the last decision point.
  ///
  /// Long enough to hear a sentence, consider it and answer — not the 15
  /// seconds a distance-based trigger would give. Erring long is cheap; erring
  /// short makes the whole feature pointless.
  final Duration leadTime;

  /// Where to look for a way off the route, as distances *before* the incident.
  ///
  /// Sampled rather than exhaustive: each probe is a routing request, and the
  /// answer only needs to be good enough to pick a junction. Coarse to fine, so
  /// the furthest usable one wins.
  final List<int> probeDistancesMetres;

  /// Walk back along [geometry] from [fromIndex] until [metres] are covered.
  static int indexBefore(List<LatLng> geometry, int fromIndex, double metres) {
    var index = fromIndex.clamp(0, geometry.length - 1);
    var walked = 0.0;
    while (index > 0 && walked < metres) {
      walked += _metres(geometry[index], geometry[index - 1]);
      index--;
    }
    return index;
  }

  /// Distance along [geometry] between two indices.
  static double distanceBetween(List<LatLng> geometry, int from, int to) {
    if (from >= to) return 0;
    var total = 0.0;
    for (var i = from; i < to && i + 1 < geometry.length; i++) {
      total += _metres(geometry[i], geometry[i + 1]);
    }
    return total;
  }

  /// Find the latest point before [incident] from which a bypass exists.
  ///
  /// Returns null when there is no way round — a real and common answer on a
  /// motorway, and one the driver deserves to be told plainly rather than
  /// offered a menu of identical choices.
  Future<DecisionPoint?> lastDecisionPoint({
    required RouteCandidate route,
    required RouteIncident incident,
    required RoutingPort port,
    required int currentIndex,
  }) async {
    final geometry = route.geometry;
    final rejoin = BypassGeometry.forIncident(incident, geometry);
    if (rejoin == null) return null;

    // Nearest probe first: the closest usable divergence is the one that costs
    // the driver least, and finding it early lets us stop.
    for (final metres in probeDistancesMetres.reversed) {
      final index = indexBefore(
        geometry,
        incident.fromIndex,
        metres.toDouble(),
      );
      if (index <= currentIndex) continue; // already passed it

      final result = await port.route(
        RouteRequest(
          origin: geometry[index],
          destination: rejoin.rejoin,
          avoidHighways: true, // leaving the main road is the whole point
        ),
      );

      if (result case RoutesFound(
        :final candidates,
      ) when candidates.isNotEmpty) {
        final bypass = candidates.first;
        // A "bypass" that is merely the blocked road again is not one. Require
        // it to be materially longer than the straight-through distance.
        final direct = distanceBetween(geometry, index, rejoin.rejoinIndex);
        if (bypass.distanceMetres > direct * 1.05) {
          return DecisionPoint(
            index: index,
            position: geometry[index],
            bypass: bypass,
          );
        }
      }
    }
    return null;
  }

  /// When to speak, given where we are and how fast.
  Announcement announcement({
    required RouteCandidate route,
    required int currentIndex,
    required DecisionPoint? decisionPoint,
    required double speedMetresPerSecond,
  }) {
    if (decisionPoint == null) {
      return const Announcement(
        decisionPoint: null,
        distanceToDecision: 0,
        timeToDecision: Duration.zero,
        overdue: true,
      );
    }

    final distance = distanceBetween(
      route.geometry,
      currentIndex,
      decisionPoint.index,
    );
    final seconds = speedMetresPerSecond <= 0
        ? double.infinity
        : distance / speedMetresPerSecond;

    return Announcement(
      decisionPoint: decisionPoint,
      distanceToDecision: distance,
      timeToDecision: seconds.isFinite
          ? Duration(seconds: seconds.round())
          : const Duration(days: 1),
      overdue: decisionPoint.index <= currentIndex,
    );
  }

  /// Should the driver be interrupted right now?
  ///
  /// Not on detection — on approach. Announcing an incident twenty minutes
  /// before the junction that matters is noise; the driver will have forgotten
  /// by the time it counts.
  bool shouldSpeakNow(Announcement announcement) {
    if (announcement.overdue) return true; // "no way round" is still news
    return announcement.timeToDecision <= leadTime;
  }
}

double _metres(LatLng a, LatLng b) {
  const degLat = 111132.0;
  final degLng = 111320.0 * _cos(a.lat * 3.1415926535897932 / 180);
  final dLat = (b.lat - a.lat) * degLat;
  final dLng = (b.lng - a.lng) * degLng;
  return _sqrt(dLat * dLat + dLng * dLng);
}

double _cos(double radians) {
  var term = 1.0, sum = 1.0;
  for (var n = 1; n <= 6; n++) {
    term *= -radians * radians / ((2 * n - 1) * (2 * n));
    sum += term;
  }
  return sum;
}

double _sqrt(double x) {
  if (x <= 0) return 0;
  var g = x;
  for (var i = 0; i < 20; i++) {
    g = 0.5 * (g + x / g);
  }
  return g;
}

/// Compute the local bypass the driver was offered.
///
/// Deliberately separate from proposing it: the routing call costs a request
/// and a second of latency, so it happens when the driver picks the option,
/// not while the prompt is being built. Returns null when no way round exists,
/// which on a motorway is the common case and the honest answer.
Future<LocalBypass?> computeLocalBypass({
  required RouteCandidate route,
  required RouteIncident incident,
  required RoutingPort port,
  required LatLng from,
  int fromIndex = 0,
}) async {
  if (!port.capabilities.contains(RoutingCapability.avoidPolygons)) {
    // Asking a provider that cannot exclude an area would return the blocked
    // road again, presented as a bypass. Refusing is the only honest answer.
    return null;
  }

  final geometry = BypassGeometry.forIncident(incident, route.geometry);
  if (geometry == null) return null;

  final result = await port.route(
    RouteRequest(
      origin: from,
      destination: geometry.rejoin,
      excludeAreas: [geometry.exclusion],
    ),
  );

  if (result is! RoutesFound || result.candidates.isEmpty) return null;
  final bypass = result.candidates.first;

  // What the driver would have driven on the original route over the same
  // stretch, so the cost quoted is the extra, not the whole leg.
  final replaced = TripMonitor.distanceBetween(
    route.geometry,
    fromIndex,
    geometry.rejoinIndex,
  );
  if (bypass.distanceMetres <= replaced * 1.02) {
    // Same road back. Valhalla honoured the exclusion or it did not; either
    // way this is not a bypass.
    return null;
  }

  final extraMetres = bypass.distanceMetres - replaced;
  final extraTime = Duration(
    seconds:
        (extraMetres /
                (bypass.distanceMetres <= 0 ? 1 : bypass.distanceMetres) *
                bypass.duration.inSeconds)
            .round(),
  );

  return LocalBypass(
    extraTime - incident.delay,
    bypass: bypass,
    rejoinIndex: geometry.rejoinIndex,
  );
}
