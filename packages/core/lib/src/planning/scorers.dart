/// Deterministic scorers.
///
/// Spike B's conclusion, and the reason this file carries most of the product's
/// intelligence: **the routing engine's options barely discriminate.** Of
/// eighteen option sets over ten trips, only five levers moved the route at
/// all. So the engine's job is to produce a handful of plausible candidates and
/// the discrimination is ours.
///
/// Every scorer is a pure function returning 0..1, where 1 is best, or `null`
/// when it cannot be computed from the data at hand. `null` matters: a
/// preference we cannot honour must be reported, never silently scored as
/// neutral. That is the same rule the routing port applies to capabilities.
library;

import 'dart:math' as math;

import '../intent/vocabulary.dart';
import '../routing/routing_port.dart';

/// Scores one candidate against the others in its set.
abstract class Scorer {
  const Scorer();

  SoftPreference get preference;

  /// Why this scorer returned `null`, for the user-facing report.
  String get unavailableBecause;

  /// 0..1, higher is better. `null` when the data does not support it.
  double? score(RouteCandidate candidate, List<RouteCandidate> all);
}

/// Maps a value onto 0..1 within the observed range, with 1 at [best].
double _normalise(
  double value,
  Iterable<double> all, {
  required bool lowIsBest,
}) {
  final min = all.reduce(math.min);
  final max = all.reduce(math.max);
  if (max - min < 1e-9) return 1.0;
  final t = (value - min) / (max - min);
  return lowIsBest ? 1.0 - t : t;
}

/// Fastest, ranked on the provider's own reported duration.
///
/// Deliberately explicit rather than trusting the engine's default route:
/// Spike B found Valhalla's default on two Marseille trips longer, slower
/// *and* tolled than the alternative. "Fastest" has to be asked for.
class DurationScorer extends Scorer {
  const DurationScorer();
  @override
  SoftPreference get preference => SoftPreference.fast;
  @override
  String get unavailableBecause => 'no duration reported';

  @override
  double? score(RouteCandidate c, List<RouteCandidate> all) => _normalise(
    c.duration.inSeconds.toDouble(),
    all.map((x) => x.duration.inSeconds.toDouble()),
    lowIsBest: true,
  );
}

class DistanceScorer extends Scorer {
  const DistanceScorer();
  @override
  SoftPreference get preference => SoftPreference.short;
  @override
  String get unavailableBecause => 'no distance reported';

  @override
  double? score(RouteCandidate c, List<RouteCandidate> all) => _normalise(
    c.distanceMetres,
    all.map((x) => x.distanceMetres),
    lowIsBest: true,
  );
}

/// Fuel economy proxy: distance, penalised by sustained high speed.
///
/// Honest about what it is. Real consumption needs elevation and a vehicle
/// model, neither of which exists yet — elevation was skipped in the Spike B
/// tile build. This ranks a short steady route above a long fast one, which is
/// directionally right and no more.
class FuelEconomyScorer extends Scorer {
  const FuelEconomyScorer();
  @override
  SoftPreference get preference => SoftPreference.fuelEconomy;
  @override
  String get unavailableBecause => 'needs elevation data and a vehicle model';

  @override
  double? score(RouteCandidate c, List<RouteCandidate> all) {
    double cost(RouteCandidate x) {
      final hours = x.duration.inSeconds / 3600.0;
      if (hours <= 0) return x.distanceMetres;
      final kmh = (x.distanceMetres / 1000.0) / hours;
      // Drag rises with the square of speed; above ~90 km/h it dominates.
      final penalty =
          1.0 + math.pow(math.max(0, kmh - 90) / 90.0, 2).toDouble();
      return x.distanceMetres * penalty;
    }

    return _normalise(cost(c), all.map(cost), lowIsBest: true);
  }
}

/// Traffic exposure: how much of the trip is delay.
///
/// Only computable when the provider reports a free-flow time alongside its
/// estimate — i.e. TomTom, not a self-hosted Valhalla.
class TrafficScorer extends Scorer {
  const TrafficScorer();
  @override
  SoftPreference get preference => SoftPreference.avoidTraffic;
  @override
  String get unavailableBecause =>
      'the routing provider reports no free-flow time to compare against';

  @override
  double? score(RouteCandidate c, List<RouteCandidate> all) {
    if (all.any((x) => x.durationNoTraffic == null)) return null;
    double delayRatio(RouteCandidate x) {
      final free = x.durationNoTraffic!.inSeconds;
      if (free <= 0) return 0;
      return (x.duration.inSeconds - free) / free;
    }

    return _normalise(delayRatio(c), all.map(delayRatio), lowIsBest: true);
  }
}

/// Curviness, used for both scenery and stress — with opposite signs.
///
/// Mean absolute bearing change per kilometre. A motorway is near zero; a
/// corniche is high. Spike B found `use_tracks` completely inert, so "belle
/// route" has no engine lever at all and must be computed from geometry.
double _curvaturePerKm(RouteCandidate c) {
  final pts = c.geometry;
  if (pts.length < 3 || c.distanceMetres <= 0) return 0;
  var total = 0.0;
  for (var i = 1; i < pts.length - 1; i++) {
    final a = _bearing(pts[i - 1], pts[i]);
    final b = _bearing(pts[i], pts[i + 1]);
    var delta = (b - a).abs() % 360;
    if (delta > 180) delta = 360 - delta;
    total += delta;
  }
  return total / (c.distanceMetres / 1000.0);
}

double _bearing(LatLng from, LatLng to) {
  final dLon = (to.lng - from.lng) * math.pi / 180;
  final lat1 = from.lat * math.pi / 180;
  final lat2 = to.lat * math.pi / 180;
  final y = math.sin(dLon) * math.cos(lat2);
  final x =
      math.cos(lat1) * math.sin(lat2) -
      math.sin(lat1) * math.cos(lat2) * math.cos(dLon);
  return math.atan2(y, x) * 180 / math.pi;
}

/// Scenic: prefers winding, non-motorway roads.
///
/// A crude proxy for a genuinely hard property. Without elevation or land
/// cover it cannot tell a mountain pass from an industrial ring road with many
/// roundabouts, and it should not pretend otherwise.
class ScenicScorer extends Scorer {
  const ScenicScorer();
  @override
  SoftPreference get preference => SoftPreference.scenic;
  @override
  String get unavailableBecause => 'needs route geometry';

  @override
  double? score(RouteCandidate c, List<RouteCandidate> all) {
    // A sparsely-sampled route is straight as far as we can tell, which is a
    // valid answer — scoring it zero is right. Only give up when *nothing* in
    // the set has usable geometry, since then there is no comparison to make.
    // Bailing on the whole set because one candidate was sparse would silently
    // disable this preference, which is the failure mode we refuse elsewhere.
    if (all.every((x) => x.geometry.length < 3)) return null;
    double appeal(RouteCandidate x) =>
        _curvaturePerKm(x) * (x.hasHighway ? 0.5 : 1.0);
    return _normalise(appeal(c), all.map(appeal), lowIsBest: false);
  }
}

/// Low stress: the inverse — steady, straight, few decisions.
class LowStressScorer extends Scorer {
  const LowStressScorer();
  @override
  SoftPreference get preference => SoftPreference.lowStress;
  @override
  String get unavailableBecause => 'needs route geometry';

  @override
  double? score(RouteCandidate c, List<RouteCandidate> all) {
    if (all.every((x) => x.geometry.length < 3)) return null;
    return _normalise(
      _curvaturePerKm(c),
      all.map(_curvaturePerKm),
      lowIsBest: true,
    );
  }
}

/// Every scorer that ranks *routes*.
///
/// [SoftPreference.night] is absent on purpose: "je préfère rouler de nuit" is
/// a preference over *departure time*, not over routes. Scoring it here would
/// be inventing a property the geometry does not have; the planner surfaces it
/// as a departure suggestion instead.
const List<Scorer> defaultScorers = [
  DurationScorer(),
  DistanceScorer(),
  FuelEconomyScorer(),
  TrafficScorer(),
  ScenicScorer(),
  LowStressScorer(),
];
