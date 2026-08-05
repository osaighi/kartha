/// Turn-by-turn guidance.
///
/// Snaps the vehicle to the route, tracks how far along it is, and decides
/// when a maneuver should be announced.
///
/// Spike A established that Ferrostar should own this eventually — its Rust
/// core does snapping, off-route detection and maneuver advancement properly,
/// and the shim is now cross-compiled for Android. This is the Dart layer that
/// makes guidance usable *today*, deliberately limited to what can be done
/// well without a graph: distance along a known polyline, and distance to the
/// next known maneuver. It does not attempt map matching.
library;

import 'dart:math' as math;

import '../routing/routing_port.dart';

/// What the driver is being told to do.
enum ManeuverKind {
  depart,
  turnLeft,
  turnRight,
  slightLeft,
  slightRight,
  sharpLeft,
  sharpRight,
  straight,
  roundabout,
  merge,
  exit,
  uTurn,
  arrive,

  /// Reaching a stop on the way, as opposed to the destination.
  ///
  /// Providers report it distinctly and it was being folded into [other], so
  /// the café the driver deliberately routed through arrived with the same
  /// blank instruction as any unrecognised manoeuvre.
  waypoint,

  other,
}

/// One instruction, positioned along the route.
class Maneuver {
  const Maneuver({
    required this.offsetMetres,
    required this.kind,
    required this.point,
    this.street,
    this.message,
    this.exit,
    this.signpost,
    this.roadNumbers = const [],
  });

  /// Distance from the start of the route at which this maneuver happens.
  final double offsetMetres;
  final ManeuverKind kind;
  final LatLng point;
  final String? street;

  /// The provider's own phrasing, already localised. Preferred over anything
  /// we would compose: it knows the street name's article and elision, which a
  /// template would get wrong in French more often than not.
  final String? message;

  /// Motorway exit number, when the manoeuvre is an exit.
  ///
  /// A driver on the A7 does not match « prenez la sortie vers Aix » against
  /// the road — they match « 25 » against the number on the gantry. Without it
  /// the instruction is correct and still hard to follow at speed.
  final String? exit;

  /// The text on the sign at the junction, as the provider reports it.
  /// Shown verbatim: it is useful precisely because it is what the sign says.
  final String? signpost;

  /// Road numbers the manoeuvre leads onto, e.g. `['A7', 'E714']`.
  final List<String> roadNumbers;

  bool get isArrival => kind == ManeuverKind.arrive;
}

/// How urgent an announcement is, which decides both wording and whether it
/// may interrupt something else.
enum AnnouncementStage {
  /// Far enough that this is information, not an instruction.
  early,

  /// Close enough to prepare: change lane, slow down.
  prepare,

  /// Act now.
  immediate,
}

class GuidanceAnnouncement {
  const GuidanceAnnouncement({
    required this.maneuver,
    required this.stage,
    required this.distanceMetres,
    required this.text,
  });

  final Maneuver maneuver;
  final AnnouncementStage stage;
  final double distanceMetres;
  final String text;
}

/// Where the vehicle is, relative to the route.
class GuidanceState {
  const GuidanceState({
    required this.geometryIndex,
    required this.snapped,
    this.followingManeuver,
    this.currentStreet,
    required this.travelledMetres,
    required this.remainingMetres,
    required this.offRouteMetres,
    required this.nextManeuver,
    required this.distanceToManeuver,
    required this.isOffRoute,
  });

  /// Where we are on the route's geometry, for looking up what applies here.
  final int geometryIndex;

  final LatLng snapped;
  final double travelledMetres;
  final double remainingMetres;

  /// Distance from the raw position to the route line.
  final double offRouteMetres;

  final Maneuver? nextManeuver;
  final double distanceToManeuver;

  /// The instruction after [nextManeuver].
  ///
  /// « Tournez à droite, **puis** tout de suite à gauche » — when two turns
  /// come close together, showing only the first is how a driver takes the
  /// right one and misses the second.
  final Maneuver? followingManeuver;

  /// The road currently being driven, taken from the last maneuver passed.
  ///
  /// The card shows where you are going; this is where you are, which is what
  /// lets a driver place themselves at a glance.
  final String? currentStreet;

  final bool isOffRoute;
}

/// Drives guidance for one route. Stateful by necessity: it remembers what has
/// already been said, so the driver is not told the same thing twice.
class GuidanceEngine {
  GuidanceEngine({
    required this.geometry,
    required this.maneuvers,
    this.offRouteThresholdMetres = 45,
    this.offRouteConfirmations = 3,
  }) : _cumulative = cumulativeDistances(geometry);

  final List<LatLng> geometry;
  final List<Maneuver> maneuvers;

  /// How far off the line counts as off-route. Generous: GPS in a city is
  /// routinely 20 m out, and a false reroute is worse than a late one.
  final double offRouteThresholdMetres;

  /// Consecutive off-route fixes before believing it. A single bad fix in a
  /// tunnel or under a bridge must not trigger a reroute.
  final int offRouteConfirmations;

  final List<double> _cumulative;
  final Set<String> _announced = {};
  int _offRouteStreak = 0;
  int _searchFrom = 0;

  double get totalMetres => _cumulative.isEmpty ? 0 : _cumulative.last;

  /// Update with a new position. Returns the state; call [announcementFor] to
  /// find out whether anything should be said.
  GuidanceState update(LatLng position) {
    final (index, snapped, distanceToLine) = _snap(position);
    // Never search backwards: a route that doubles back on itself would
    // otherwise snap to the wrong pass and the distance would jump.
    _searchFrom = index;

    final travelled = _cumulative[index] + _metres(geometry[index], snapped);
    final next = _nextManeuver(travelled);
    final after = _maneuverAfter(next);
    final current = _lastPassed(travelled);

    if (distanceToLine > offRouteThresholdMetres) {
      _offRouteStreak++;
    } else {
      _offRouteStreak = 0;
    }
    final offRoute = _offRouteStreak >= offRouteConfirmations;

    return GuidanceState(
      geometryIndex: index,
      snapped: snapped,
      travelledMetres: travelled,
      remainingMetres: math.max(0, totalMetres - travelled),
      offRouteMetres: distanceToLine,
      nextManeuver: next,
      followingManeuver: after,
      // Only when actually on the route. currentStreet is the street of the
      // last passed *maneuver*, projected onto the line — meaningful while you
      // follow it, and a lie once you have left it, when it would name the
      // planned road rather than the one under the wheels.
      currentStreet: offRoute ? null : current?.street,
      distanceToManeuver: next == null
          ? double.infinity
          : math.max(0, next.offsetMetres - travelled),
      isOffRoute: offRoute,
    );
  }

  /// What to say now, or null if nothing is due.
  ///
  /// Each maneuver is announced at most once per stage. Thresholds scale with
  /// speed: at 130 km/h, 300 m is under nine seconds' warning, which is not
  /// enough to change lane.
  GuidanceAnnouncement? announcementFor(
    GuidanceState state, {
    double speedMetresPerSecond = 13.9, // ~50 km/h
  }) {
    final maneuver = state.nextManeuver;
    if (maneuver == null || state.isOffRoute) return null;

    final distance = state.distanceToManeuver;
    final speed = math.max(speedMetresPerSecond, 5.0);

    // Seconds of warning, converted to metres for the current speed.
    final immediate = math.max(30.0, speed * 3);
    final prepare = math.max(150.0, speed * 12);
    final early = math.max(600.0, speed * 45);

    AnnouncementStage? stage;
    if (distance <= immediate) {
      stage = AnnouncementStage.immediate;
    } else if (distance <= prepare) {
      stage = AnnouncementStage.prepare;
    } else if (distance <= early) {
      stage = AnnouncementStage.early;
    }
    if (stage == null) return null;

    final key = '${maneuver.offsetMetres}:${stage.name}';
    if (!_announced.add(key)) return null;

    var text = phrase(maneuver, stage, distance);

    // "puis" chaining, the way a modern nav app warns of a second turn hard on the heels of
    // the first — the case where taking the first correctly still leaves the
    // driver unready for the second. Only at the immediate stage, only when the
    // two are close enough that they read as one move, and only for a real turn
    // after (not an arrival, which the arrival announcement already covers).
    if (stage == AnnouncementStage.immediate && !maneuver.isArrival) {
      final after = _maneuverAfter(maneuver);
      if (after != null && !after.isArrival) {
        final gap = after.offsetMetres - maneuver.offsetMetres;
        if (gap > 0 && gap <= 150) {
          final base = maneuver.message ?? _fallback(maneuver);
          text = '$base, puis ${_fallback(after)}.';
        }
      }
    }

    return GuidanceAnnouncement(
      maneuver: maneuver,
      stage: stage,
      distanceMetres: distance,
      text: text,
    );
  }

  /// French phrasing.
  ///
  /// The provider's own message is used verbatim wherever possible — it
  /// handles the article and elision of street names, which a template gets
  /// wrong more often than right in French ("sur le Rue Sainte").
  static String phrase(
    Maneuver maneuver,
    AnnouncementStage stage,
    double metres,
  ) {
    final base = maneuver.message ?? _fallback(maneuver);
    if (maneuver.isArrival) {
      return stage == AnnouncementStage.immediate
          ? 'Vous êtes arrivé.'
          : 'Arrivée dans ${_round(metres)}.';
    }
    return switch (stage) {
      AnnouncementStage.early => 'Dans ${_round(metres)}, $base.',
      AnnouncementStage.prepare => 'Dans ${_round(metres)}, $base.',
      AnnouncementStage.immediate => '$base, maintenant.',
    };
  }

  static String _round(double metres) {
    if (metres >= 1000) {
      final km = metres / 1000;
      return '${km.toStringAsFixed(km >= 10 ? 0 : 1).replaceAll('.', ',')} kilomètres';
    }
    // Spoken distances are rounded: "dans 347 mètres" sounds like a machine
    // and is no more useful than "dans 350 mètres". Rounding to 100 too early
    // understates the distance — 347 became "300 mètres", which arrives sooner
    // than the driver expects.
    final step = metres >= 500 ? 100 : 50;
    final rounded = (metres / step).round() * step;
    return '${rounded <= 0 ? step : rounded} mètres';
  }

  static String _fallback(Maneuver m) => switch (m.kind) {
    ManeuverKind.turnLeft => 'tournez à gauche',
    ManeuverKind.turnRight => 'tournez à droite',
    ManeuverKind.slightLeft => 'serrez à gauche',
    ManeuverKind.slightRight => 'serrez à droite',
    ManeuverKind.sharpLeft => 'tournez fortement à gauche',
    ManeuverKind.sharpRight => 'tournez fortement à droite',
    ManeuverKind.roundabout => 'prenez le rond-point',
    ManeuverKind.merge => 'insérez-vous',
    ManeuverKind.exit => 'prenez la sortie',
    ManeuverKind.uTurn => 'faites demi-tour',
    ManeuverKind.arrive => 'vous êtes arrivé',
    ManeuverKind.waypoint => 'vous arrivez à votre arrêt',
    ManeuverKind.depart => 'c\'est parti',
    _ => 'continuez tout droit',
  };

  Maneuver? _maneuverAfter(Maneuver? next) {
    if (next == null) return null;
    final i = maneuvers.indexOf(next);
    return i >= 0 && i + 1 < maneuvers.length ? maneuvers[i + 1] : null;
  }

  /// The last instruction already passed, whose street is the one under the
  /// wheels now.
  Maneuver? _lastPassed(double travelled) {
    Maneuver? last;
    for (final m in maneuvers) {
      if (m.offsetMetres <= travelled + 5) {
        if (m.street != null) last = m;
      } else {
        break;
      }
    }
    return last;
  }

  Maneuver? _nextManeuver(double travelled) {
    for (final m in maneuvers) {
      // A small tolerance stops the current maneuver being repeated the moment
      // it is passed.
      if (m.offsetMetres > travelled - 5) return m;
    }
    return null;
  }

  /// Nearest point on the polyline, searching forward only.
  (int, LatLng, double) _snap(LatLng position) {
    var bestIndex = _searchFrom;
    var bestPoint = geometry[_searchFrom];
    var bestDistance = double.infinity;

    // Bounded lookahead: the whole polyline would be O(n) per fix on a route
    // with thousands of points, several times a second.
    final end = math.min(geometry.length - 1, _searchFrom + 400);
    for (var i = _searchFrom; i < end; i++) {
      final candidate = _closestOnSegment(
        position,
        geometry[i],
        geometry[i + 1],
      );
      final d = _metres(position, candidate);
      if (d < bestDistance) {
        bestDistance = d;
        bestIndex = i;
        bestPoint = candidate;
      }
    }
    return (bestIndex, bestPoint, bestDistance);
  }

  static LatLng _closestOnSegment(LatLng p, LatLng a, LatLng b) {
    final scale = math.cos(a.lat * math.pi / 180);
    final ax = a.lng * scale, ay = a.lat;
    final bx = b.lng * scale, by = b.lat;
    final px = p.lng * scale, py = p.lat;

    final dx = bx - ax, dy = by - ay;
    final lengthSq = dx * dx + dy * dy;
    if (lengthSq == 0) return a;

    var t = ((px - ax) * dx + (py - ay) * dy) / lengthSq;
    t = t.clamp(0.0, 1.0);
    return LatLng(ay + t * dy, (ax + t * dx) / scale);
  }

  /// Distance from the start at each geometry index. Shared with
  /// [RouteClock], which needs the same measure along the same line.
  static List<double> cumulativeDistances(List<LatLng> geometry) {
    final out = <double>[0];
    for (var i = 0; i + 1 < geometry.length; i++) {
      out.add(out.last + _metres(geometry[i], geometry[i + 1]));
    }
    return out;
  }

  static double _metres(LatLng a, LatLng b) {
    const degLat = 111132.0;
    final degLng = 111320.0 * math.cos(a.lat * math.pi / 180);
    final dLat = (b.lat - a.lat) * degLat;
    final dLng = (b.lng - a.lng) * degLng;
    return math.sqrt(dLat * dLat + dLng * dLng);
  }
}

/// A stretch of road with a posted limit.
class SpeedLimitSection {
  const SpeedLimitSection({
    required this.fromIndex,
    required this.toIndex,
    required this.kmh,
  });
  final int fromIndex;
  final int toIndex;
  final int kmh;
}

/// One lane at a junction, and whether it leads where we are going.
class Lane {
  const Lane({required this.directions, required this.follow});

  /// Every direction this lane serves: LEFT, STRAIGHT, RIGHT…
  final List<String> directions;

  /// True when this is a lane to be in. The distinction is the whole value of
  /// lane guidance: five arrows are noise, two highlighted ones are an answer.
  final bool follow;
}

/// Lanes for one junction, positioned on the route.
class LaneSection {
  const LaneSection({
    required this.fromIndex,
    required this.toIndex,
    required this.lanes,
  });
  final int fromIndex;
  final int toIndex;
  final List<Lane> lanes;

  bool get hasGuidance => lanes.any((l) => l.follow);
}

/// Looks up what applies at a point on the route.
///
/// Both are ranges over geometry indices, so a linear scan is enough at the
/// sizes involved and avoids keeping a parallel index in sync with the route.
extension RouteContext on List<SpeedLimitSection> {
  int? limitAt(int index) {
    for (final s in this) {
      if (index >= s.fromIndex && index <= s.toIndex) return s.kmh;
    }
    return null;
  }
}

extension LaneContext on List<LaneSection> {
  /// The lane set the driver is approaching, if one is close enough to matter.
  LaneSection? approaching(int index, {int lookaheadPoints = 60}) {
    LaneSection? best;
    for (final s in this) {
      if (s.toIndex < index) continue;
      if (s.fromIndex > index + lookaheadPoints) continue;
      if (!s.hasGuidance) continue;
      if (best == null || s.fromIndex < best.fromIndex) best = s;
    }
    return best;
  }
}

/// Where the vehicle will be at a given moment along a route.
///
/// The piece a timed stop needs. « Une halte à midi » is not answerable by
/// searching the whole route for the cheapest detour — that puts lunch ten
/// minutes from home. It is answerable by asking where the driver will be at
/// noon, then searching around *that* point.
///
/// Assumes the route's average pace, which is the honest approximation: the
/// provider's per-segment timings are not exposed, and a lunch stop tolerates
/// being twenty minutes out.
class RouteClock {
  RouteClock({
    required this.geometry,
    required this.totalDuration,
    required this.departure,
  }) : _cumulative = GuidanceEngine.cumulativeDistances(geometry);

  final List<LatLng> geometry;
  final Duration totalDuration;
  final DateTime departure;

  final List<double> _cumulative;

  double get totalMetres => _cumulative.isEmpty ? 0 : _cumulative.last;

  DateTime get arrival => departure.add(totalDuration);

  /// The point reached at [when], or null when that falls outside the trip.
  ///
  /// Returning null rather than clamping matters: asking for a lunch stop on a
  /// forty-minute drive has no answer, and silently choosing the destination
  /// would be worse than saying so.
  LatLng? positionAt(DateTime when) {
    if (totalMetres <= 0 || totalDuration.inSeconds <= 0) return null;
    final elapsed = when.difference(departure);
    if (elapsed.isNegative || elapsed > totalDuration) return null;

    final fraction = elapsed.inSeconds / totalDuration.inSeconds;
    final target = totalMetres * fraction;

    for (var i = 0; i + 1 < _cumulative.length; i++) {
      if (_cumulative[i + 1] >= target) {
        final span = _cumulative[i + 1] - _cumulative[i];
        final t = span <= 0 ? 0.0 : (target - _cumulative[i]) / span;
        final a = geometry[i], b = geometry[i + 1];
        return LatLng(a.lat + (b.lat - a.lat) * t, a.lng + (b.lng - a.lng) * t);
      }
    }
    return geometry.last;
  }

  /// When the vehicle passes the point at [index].
  DateTime timeAt(int index) {
    if (totalMetres <= 0) return departure;
    final i = index.clamp(0, _cumulative.length - 1);
    final fraction = _cumulative[i] / totalMetres;
    return departure.add(
      Duration(seconds: (totalDuration.inSeconds * fraction).round()),
    );
  }
}
