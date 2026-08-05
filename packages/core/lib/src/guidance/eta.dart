/// Arrival time, and how much to trust it.
///
/// The naive version — remaining distance over total distance, times the
/// route's duration — is wrong in a specific way: it assumes the rest of the
/// trip has the same average speed as the whole, so leaving a town onto a
/// motorway makes it pessimistic for the next twenty minutes, and the reverse
/// on arrival.
///
/// This blends that route-shaped estimate with the speed actually observed,
/// weighting the observation more as the trip shortens — near the destination
/// the last few minutes of real driving predict the arrival better than the
/// plan does.
library;

import 'dart:collection';

/// An arrival estimate with its provenance attached, so the UI can show a
/// figure it is entitled to show.
class Eta {
  const Eta({
    required this.remaining,
    required this.arrival,
    required this.remainingMetres,
    required this.confidence,
  });

  final Duration remaining;
  final DateTime arrival;
  final double remainingMetres;

  /// 0..1. Low early in a trip with no speed history, higher once the observed
  /// speed and the plan agree.
  final double confidence;

  bool get isRough => confidence < 0.4;
}

/// Tracks progress and produces an [Eta] on each update.
class EtaEstimator {
  EtaEstimator({
    required this.routeDuration,
    required this.routeMetres,
    this.window = 12,
  });

  /// The provider's own duration for the whole route, traffic included where
  /// it had traffic. The baseline this refines rather than replaces.
  final Duration routeDuration;
  final double routeMetres;

  /// How many recent samples feed the observed speed. Twelve fixes is roughly
  /// the last half-minute at 2 Hz — long enough to survive a red light, short
  /// enough to notice a motorway.
  final int window;

  final Queue<(DateTime, double)> _samples = Queue();

  /// Feed a new position along the route.
  ///
  /// [travelledMetres] comes from the guidance engine, which measures along
  /// the polyline rather than as the crow flies.
  Eta update({required double travelledMetres, required DateTime now}) {
    _samples.addLast((now, travelledMetres));
    while (_samples.length > window) {
      _samples.removeFirst();
    }

    final remainingMetres = (routeMetres - travelledMetres).clamp(
      0,
      routeMetres,
    );

    // What the plan implies for the remaining distance.
    final planned = routeMetres <= 0
        ? Duration.zero
        : Duration(
            seconds: (routeDuration.inSeconds * (remainingMetres / routeMetres))
                .round(),
          );

    final observed = _observedSpeed();
    if (observed == null || observed < 1.0) {
      // Stopped or no history: the plan is all we have, and saying so through
      // low confidence is better than presenting it as measured.
      return Eta(
        remaining: planned,
        arrival: now.add(planned),
        remainingMetres: remainingMetres.toDouble(),
        confidence: _samples.length < 3 ? 0.2 : 0.35,
      );
    }

    final measured = Duration(seconds: (remainingMetres / observed).round());

    // The observation may pull the arrival EARLIER — you are outrunning the
    // plan — but it must never push it later: a momentary crawl for a light, a
    // roundabout or a short queue drops the short-window speed, and
    // remaining/observed then balloons across the whole rest of the trip. That
    // was the jump the driver saw when slowing or stopping. a modern nav app does not
    // inflate the remaining trip for a brief slowdown, because the plan already
    // carries the traffic; so the plan is the ceiling. When genuinely stuck,
    // the arrival clock still drifts later on its own, since it is now+remaining
    // and now keeps moving.
    final measuredForBlend = measured > planned ? planned : measured;

    // Weight the observation more as the trip shortens. Early on, the plan
    // knows about roads ahead that the last thirty seconds cannot predict.
    final progress = routeMetres <= 0
        ? 1.0
        : (travelledMetres / routeMetres).clamp(0.0, 1.0);
    final observedWeight = (0.3 + 0.5 * progress).clamp(0.0, 0.8);

    final blended = Duration(
      seconds:
          (planned.inSeconds * (1 - observedWeight) +
                  measuredForBlend.inSeconds * observedWeight)
              .round(),
    );

    // Agreement uses the raw measurement, not the capped one: when the two
    // genuinely disagree — a real crawl — confidence should drop and the figure
    // read as rough, even though the number shown leans on the plan.
    final ratio = planned.inSeconds == 0
        ? 1.0
        : (measured.inSeconds / planned.inSeconds).clamp(0.2, 5.0);
    final agreement = 1.0 - ((ratio - 1).abs() / 2).clamp(0.0, 1.0);

    return Eta(
      remaining: blended,
      arrival: now.add(blended),
      remainingMetres: remainingMetres.toDouble(),
      confidence: (0.4 + 0.6 * agreement).clamp(0.0, 1.0),
    );
  }

  /// Metres per second over the sample window, or null when there is not
  /// enough history or the vehicle has not moved.
  double? _observedSpeed() {
    if (_samples.length < 3) return null;
    final first = _samples.first, last = _samples.last;
    final seconds = last.$1.difference(first.$1).inMilliseconds / 1000.0;
    final metres = last.$2 - first.$2;
    if (seconds <= 0 || metres <= 0) return null;
    return metres / seconds;
  }
}

/// `20:46` — the form a driver reads at a glance.
String formatClock(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// `12 min`, or `1 h 05` past an hour.
String formatRemaining(Duration d) {
  if (d.inMinutes < 60) return '${d.inMinutes} min';
  final h = d.inHours;
  final m = d.inMinutes % 60;
  return '$h h ${m.toString().padLeft(2, '0')}';
}

/// `8,3 km` or `450 m`, with the French decimal comma.
///
/// [metric] false gives miles and yards. Threading it through rather than
/// reading a global keeps this pure — and a units switch that the formatter
/// ignores is worse than no switch at all, which is exactly what shipped.
String formatDistance(double metres, {bool metric = true}) {
  if (!metric) return _imperial(metres);
  // Never "0 m": rounding to the nearest 50 turns anything under 25 m into
  // zero, which on a maneuver card reads as a broken app rather than as
  // "now". Below the rounding step the honest word is the instruction itself.
  if (metres < 25) return 'maintenant';
  if (metres < 1000) return '${(metres / 50).round() * 50} m';
  final km = metres / 1000;
  return '${km.toStringAsFixed(km >= 10 ? 0 : 1).replaceAll('.', ',')} km';
}

String _imperial(double metres) {
  final yards = metres * 1.09361;
  if (yards < 30) return 'maintenant';
  if (yards < 1760) {
    final step = yards >= 500 ? 100 : 50;
    return '${(yards / step).round() * step} yd';
  }
  final miles = metres / 1609.344;
  return '${miles.toStringAsFixed(miles >= 10 ? 0 : 1)} mi';
}
