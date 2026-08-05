/// The routing seam.
///
/// *Chaque fournisseur peut être remplacé* has an obvious failure mode: an
/// interface narrow enough that every provider satisfies it is too narrow to
/// express any intent. Valhalla's costing options, TomTom's time-dependent
/// traffic and GraphHopper's custom models differ in kind, not just in
/// spelling.
///
/// So each adapter declares what it can do and the planner adapts. The rule
/// that matters: **an unsupported capability is reported, never silently
/// ignored.** Spike B found `use_tracks` accepted and inert on all ten test
/// trips — the user cannot tell a dropped preference from an honoured one, so
/// the port must say.
library;

import '../guidance/guidance.dart';
import '../intent/trip_intent.dart';
import '../intent/vocabulary.dart';

/// A WGS84 point.
class LatLng {
  const LatLng(this.lat, this.lng);
  final double lat;
  final double lng;

  @override
  String toString() => '($lat, $lng)';

  @override
  bool operator ==(Object other) =>
      other is LatLng && other.lat == lat && other.lng == lng;

  @override
  int get hashCode => Object.hash(lat, lng);
}

/// What an adapter can actually do.
enum RoutingCapability {
  /// Honours a departure time, using historical or live traffic. Without this,
  /// `arriveBefore` cannot be evaluated at all: Spike B measured a vanilla
  /// self-hosted Valhalla returning identical routes *and identical durations*
  /// for every `date_time`, on all ten trips.
  timeDependent,

  /// Accepts an arrival deadline directly and solves for the departure time.
  arriveBy,

  /// Can exclude an area. Note Valhalla caps a ring at 10 km circumference and
  /// forbids endpoints inside it, so this being present does not mean a real
  /// low-emission zone is expressible.
  avoidPolygons,

  tollControl,
  highwayControl,

  /// Returns genuinely different alternatives. Spike B's best candidate
  /// generator: one request, a materially different route on 9 of 10 trips.
  alternates,

  evProfile,
  liveTraffic,
  isochrone,
}

/// A routing request, already resolved to coordinates.
///
/// The planner builds this from a [TripIntent] once places have been geocoded;
/// adapters never see an utterance.
class RouteRequest {
  const RouteRequest({
    required this.origin,
    required this.destination,
    this.via = const [],
    this.profile = VehicleProfile.car,
    this.avoidTolls = false,
    this.avoidHighways = false,
    this.departAt,
    this.arriveBy,
    this.alternates = 0,
    this.excludeAreas = const [],
    this.heading,
  });

  final LatLng origin;
  final LatLng destination;
  final List<LatLng> via;
  final VehicleProfile profile;
  final bool avoidTolls;
  final bool avoidHighways;

  /// Absolute departure instant. Requires [RoutingCapability.timeDependent].
  final DateTime? departAt;

  /// Absolute arrival deadline. Requires [RoutingCapability.arriveBy].
  final DateTime? arriveBy;

  /// How many alternatives to ask for beyond the primary route.
  final int alternates;

  /// Direction of travel at the origin, in degrees (0 = north, 90 = east).
  ///
  /// A hint, not a constraint: at a junction or a point between two roads the
  /// router snaps the start to the nearest road, which from a standstill can
  /// be the wrong one — "il me fait partir sur Chemin des Maures alors que je
  /// suis sur Chemin des Combes". Given a heading it snaps to the road that
  /// matches where the car is actually pointed. Null when stationary, since
  /// then there is no direction to give.
  final int? heading;

  /// Closed rings the route must not enter.
  ///
  /// Used for a local bypass: a small box around an incident. Not for a
  /// low-emission zone — Valhalla caps a ring at 10 km circumference and
  /// forbids endpoints inside it (Spike B), which a real ZFE exceeds.
  final List<List<LatLng>> excludeAreas;

  /// The capabilities this request actually needs.
  ///
  /// [arriveBy] implies [RoutingCapability.timeDependent]: solving for a
  /// departure that meets a deadline is a time-dependent problem by
  /// definition, so an adapter claiming one without the other is incoherent.
  Set<RoutingCapability> get required => {
    if (departAt != null || arriveBy != null) RoutingCapability.timeDependent,
    if (arriveBy != null) RoutingCapability.arriveBy,
    if (avoidTolls) RoutingCapability.tollControl,
    if (avoidHighways) RoutingCapability.highwayControl,
    if (alternates > 0) RoutingCapability.alternates,
    if (excludeAreas.isNotEmpty) RoutingCapability.avoidPolygons,
  };
}

/// One candidate route.
///
/// [duration] is whatever the provider considers its best estimate. The
/// no-traffic and historical figures are carried separately when available,
/// because together they bound the uncertainty — which is what lets a deadline
/// answer be "likely / risky / impossible" rather than a false precision.
class RouteCandidate {
  const RouteCandidate({
    required this.distanceMetres,
    required this.duration,
    required this.geometry,
    this.durationNoTraffic,
    this.durationHistoricTraffic,
    this.hasToll = false,
    this.hasHighway = false,
    this.hasFerry = false,
    this.label,
    this.incidents = const [],
    this.maneuvers = const [],
    this.speedLimits = const [],
    this.laneSections = const [],
    this.raw,
  });

  final double distanceMetres;
  final Duration duration;
  final List<LatLng> geometry;

  /// Travel time assuming free-flow. Lower bound of the uncertainty band.
  final Duration? durationNoTraffic;

  /// Travel time from typical speeds for that day and hour.
  final Duration? durationHistoricTraffic;

  final bool hasToll;
  final bool hasHighway;
  final bool hasFerry;

  /// Which option set produced this candidate, for explanation.
  final String? label;

  /// Known problems on this route, located on [geometry].
  ///
  /// Surfacing these **at planning time** is the point: the driver is
  /// stationary and attentive, so a real choice can be offered. Mid-trip
  /// handling is then only for incidents that appear after departure.
  final List<RouteIncident> incidents;

  /// Turn-by-turn instructions, positioned along [geometry] by their distance
  /// from the start. Empty when the provider was not asked for them.
  final List<Maneuver> maneuvers;

  /// Posted limits along the route, as ranges over [geometry].
  final List<SpeedLimitSection> speedLimits;

  /// Lane guidance at junctions, as ranges over [geometry].
  final List<LaneSection> laneSections;

  /// The provider's untouched response, for debugging. Never relied upon.
  final Object? raw;

  /// The plausible spread of arrival times, when the provider gives enough to
  /// compute one. `null` means the provider offered a single number and we
  /// should not invent a band around it.
  (Duration, Duration)? get uncertaintyBand {
    final low = durationNoTraffic;
    final high = durationHistoricTraffic ?? duration;
    if (low == null) return null;
    return low <= high ? (low, high) : (high, low);
  }
}

/// What kind of thing is in the way. Kept coarse on purpose: the difference
/// that matters to a driver is "can I get through" and "how long", not the
/// provider's taxonomy.
enum IncidentKind { accident, roadWorks, closure, congestion, weather, other }

/// A problem located on the active route.
///
/// [fromIndex] and [toIndex] point into the route's own geometry, which is what
/// makes a local bypass computable: we know exactly where to rejoin.
class RouteIncident {
  const RouteIncident({
    required this.kind,
    required this.fromIndex,
    required this.toIndex,
    required this.delay,
    this.effectiveSpeedKmh,
    this.description,
  });

  final IncidentKind kind;
  final int fromIndex;
  final int toIndex;
  final Duration delay;
  final double? effectiveSpeedKmh;
  final String? description;

  bool get isBlocking =>
      kind == IncidentKind.closure ||
      (effectiveSpeedKmh != null && effectiveSpeedKmh! < 10);
}

/// The outcome of a routing request.
///
/// "No route exists" and "I cannot express your constraint" are different
/// answers, and both are legitimate. Collapsing either into an empty list is
/// how silent degradation gets shipped.
sealed class RoutingResult {
  const RoutingResult();
}

class RoutesFound extends RoutingResult {
  const RoutesFound(this.candidates);
  final List<RouteCandidate> candidates;
}

/// The provider looked and found nothing — e.g. truck restrictions on the only
/// approach. Spike B saw this on 3 of 10 trips for the truck profile, and it
/// was correct each time.
class NoRouteFound extends RoutingResult {
  const NoRouteFound(this.reason);
  final String reason;
}

/// The request needed something this adapter cannot do. Reported so the caller
/// can fall back to another provider or tell the user, rather than receiving a
/// route that quietly ignores half the request.
class CapabilityMissing extends RoutingResult {
  const CapabilityMissing(this.missing);
  final Set<RoutingCapability> missing;

  @override
  String toString() =>
      'CapabilityMissing(${missing.map((c) => c.name).join(', ')})';
}

class RoutingFailed extends RoutingResult {
  const RoutingFailed(this.message);
  final String message;
}

/// A routing provider.
abstract class RoutingPort {
  /// A short stable identifier, used in logs and in the capability matrix.
  String get name;

  Set<RoutingCapability> get capabilities;

  /// Never throws for a routing-domain problem — those are [RoutingResult]
  /// values. Transport failures surface as [RoutingFailed].
  Future<RoutingResult> route(RouteRequest request);

  /// Shared guard: refuse rather than silently drop.
  CapabilityMissing? checkCapabilities(RouteRequest request) {
    final missing = request.required.difference(capabilities);
    return missing.isEmpty ? null : CapabilityMissing(missing);
  }
}
