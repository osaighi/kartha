/// Turning a whole intent into a trip, stops included.
///
/// The planner routes between points. This is the layer above it that decides
/// *which* points, and it is where the project's differentiating feature
/// actually happens: « emmène-moi à Cassis en passant par un café avec
/// parking » needs a first route to exist before the café can be chosen, then
/// a second route through it.
///
/// Two passes, deliberately. Choosing a café before knowing the road would
/// pick one near the straight line rather than near the drive.
library;

import '../intent/trip_intent.dart';
import '../intent/vocabulary.dart';
import '../guidance/guidance.dart';
import '../places/places_port.dart';
import '../routing/routing_port.dart';
import 'planner.dart';

/// A stop that was requested, and what became of it.
class ResolvedStop {
  const ResolvedStop({required this.requested, this.chosen, this.reason});

  final Stop requested;

  /// null when nothing suitable was found.
  final Poi? chosen;

  /// Why it could not be honoured. Present exactly when [chosen] is null.
  final String? reason;

  bool get honoured => chosen != null;
}

/// A plan plus the account of what happened to the stops.
class ComposedTrip {
  const ComposedTrip({
    required this.plan,
    this.stops = const [],
    this.destinationPoi,
  });

  final Plan plan;
  final List<ResolvedStop> stops;

  /// Set when the destination itself was a category — « trouve-moi un café » —
  /// so the UI can name what it settled on.
  final Poi? destinationPoi;

  /// Stops the user asked for and did not get. Reported, never swallowed.
  Iterable<ResolvedStop> get unhonoured => stops.where((s) => !s.honoured);
}

/// Composes a trip from an intent whose places are already coordinates,
/// except for the category ones this resolves.
class TripComposer {
  const TripComposer({required this.planner, required this.places, this.now});

  final Planner planner;
  final PlacesPort places;

  /// Injectable clock, so timed stops are testable.
  final DateTime Function()? now;

  DateTime get _now => (now ?? DateTime.now)();

  /// [destination] must already be resolved unless the intent's destination is
  /// a category, in which case pass the origin and let this choose.
  Future<ComposedTrip> compose({
    required TripIntent intent,
    required LatLng origin,
    LatLng? destination,
    int? heading,
  }) async {
    // A category destination with no route yet: search around the origin.
    Poi? destinationPoi;
    var target = destination;
    if (target == null) {
      final place = intent.destination;
      if (place == null || place.kind != PlaceKind.category) {
        return ComposedTrip(
          plan: const Plan(
            routes: [],
            provider: 'none',
            problem: NoRouteFound('no destination to route to'),
          ),
        );
      }
      final found = await places.searchNear(
        PoiQuery(category: place.value ?? '', filters: place.filters),
        origin,
      );
      if (found.isEmpty) {
        return ComposedTrip(
          plan: Plan(
            routes: const [],
            provider: 'none',
            problem: NoRouteFound('rien de type "${place.value}" à proximité'),
          ),
        );
      }
      destinationPoi = found.first;
      target = found.first.position;
    }

    // First pass: the road as it would be with no stops.
    final first = await planner.plan(
      intent: intent,
      origin: origin,
      destination: target,
      heading: heading,
    );

    final categoryStops = intent.stops
        .where((s) => s.kind == PlaceKind.category)
        .toList();
    if (first.best == null || categoryStops.isEmpty) {
      return ComposedTrip(plan: first, destinationPoi: destinationPoi);
    }

    // Second pass: choose stops along that road, then route through them.
    final geometry = first.best!.candidate.geometry;
    final resolved = <ResolvedStop>[];
    final vias = <LatLng>[];

    // When the driver names a time, the stop belongs where they will actually
    // be then — not at the cheapest detour, which on a long drive is minutes
    // from home.
    final departure = _departureOf(intent);
    final clock = RouteClock(
      geometry: geometry,
      totalDuration: first.best!.candidate.duration,
      departure: departure,
    );

    for (final stop in categoryStops) {
      final anchor = _anchorInstant(stop.anchorTime, departure);
      final target = anchor == null ? null : clock.positionAt(anchor);

      if (anchor != null && target == null) {
        // The named hour falls outside the trip: a lunch stop on a forty
        // minute drive has no answer, and quietly choosing somewhere would be
        // worse than saying so.
        resolved.add(
          ResolvedStop(
            requested: stop,
            reason:
                '${stop.anchorTime} tombe en dehors du trajet '
                '(départ ${_hhmm(departure)}, arrivée ${_hhmm(clock.arrival)})',
          ),
        );
        continue;
      }

      final found = target != null
          ? await places.searchNear(
              PoiQuery(category: stop.value ?? '', filters: stop.filters),
              target,
            )
          : await places.searchAlongRoute(
              PoiQuery(category: stop.value ?? '', filters: stop.filters),
              geometry,
            );
      if (found.isEmpty) {
        resolved.add(
          ResolvedStop(
            requested: stop,
            reason: 'rien de type "${stop.value}" sur cet itinéraire',
          ),
        );
        continue;
      }
      // Being open matters more than being close. An excellent restaurant
      // shut on a Monday is worth nothing, and for a lunch stop that is the
      // decision — no rating provider we checked is free, but opening hours
      // are, and they are the more useful signal.
      final ranked = found.toList()
        ..sort((a, b) {
          if (anchor != null) {
            final rank =
                _openRank(a.openAt(anchor)) - _openRank(b.openAt(anchor));
            if (rank != 0) return rank;
          }
          return a.detour.compareTo(b.detour);
        });

      final best = ranked.first;
      if (anchor != null && best.openAt(anchor) == OpenAtTime.closed) {
        // Everything nearby is shut at that hour. Saying so beats sending the
        // driver to a closed door.
        resolved.add(
          ResolvedStop(
            requested: stop,
            reason: 'rien d\'ouvert vers ${stop.anchorTime} par ici',
          ),
        );
        continue;
      }

      resolved.add(ResolvedStop(requested: stop, chosen: best));
      vias.add(best.position);
    }

    // Vias are ordered, and a router honours the order it is given.
    //
    // They were appended in the order the driver happened to say them, which
    // is not the order they occur on the road. Ask for fuel and a coffee, get
    // a filling station at 60% of the way and a café at 20%, and the route
    // drives to the station, doubles back for the coffee, then turns round
    // again — tens of kilometres of backtracking for a stop that was meant to
    // be on the way.
    //
    // Sorting by progress along the road can reorder what someone said, and
    // that is the lesser harm: the app cannot tell "d'abord, puis" as a
    // sequence from "et aussi" as a set, and nobody wants the zigzag either
    // way.
    vias.sort(
      (a, b) =>
          _progressAlong(geometry, a).compareTo(_progressAlong(geometry, b)),
    );

    if (vias.isEmpty) {
      return ComposedTrip(
        plan: first,
        stops: resolved,
        destinationPoi: destinationPoi,
      );
    }

    final withStops = await planner.plan(
      intent: intent,
      origin: origin,
      destination: target,
      via: vias,
      heading: heading,
    );

    // If routing through the stops failed, the trip without them is still
    // useful — and saying which stops were lost beats returning nothing.
    if (withStops.best == null) {
      return ComposedTrip(
        plan: first,
        stops: [
          for (final s in resolved)
            ResolvedStop(
              requested: s.requested,
              reason: 'impossible de passer par cet arrêt',
            ),
        ],
        destinationPoi: destinationPoi,
      );
    }

    return ComposedTrip(
      plan: withStops,
      stops: resolved,
      destinationPoi: destinationPoi,
    );
  }

  /// Open first, unknown next, closed last.
  ///
  /// Unknown ranks above closed rather than being excluded: a provider with no
  /// hours for a village restaurant is common, and dropping those would leave
  /// nothing on half the routes in rural France.
  static int _openRank(OpenAtTime state) => switch (state) {
    OpenAtTime.open => 0,
    OpenAtTime.unknown => 1,
    OpenAtTime.closed => 2,
  };

  /// When the trip starts: an explicit `depart_after`, or now.
  DateTime _departureOf(TripIntent intent) {
    for (final h in intent.hard) {
      if (h is DepartAfter) {
        final instant = h.instant;
        if (instant != null) return instant;
        final clock = _parseClock(h.time, _now);
        if (clock != null) return clock;
      }
    }
    return _now;
  }

  /// `HH:MM` resolved against the departure day, so a stop at 12:00 on a trip
  /// leaving tomorrow morning means tomorrow's noon.
  /// Index of the point on [geometry] nearest to [where].
  ///
  /// Straight-line comparison on squared degrees: only the ordering matters,
  /// so the cost of a proper distance is wasted here.
  static int _progressAlong(List<LatLng> geometry, LatLng where) {
    var bestIndex = 0;
    var bestScore = double.infinity;
    for (var i = 0; i < geometry.length; i++) {
      final dLat = geometry[i].lat - where.lat;
      final dLng = geometry[i].lng - where.lng;
      final score = dLat * dLat + dLng * dLng;
      if (score < bestScore) {
        bestScore = score;
        bestIndex = i;
      }
    }
    return bestIndex;
  }

  static DateTime? _anchorInstant(String? hhmm, DateTime departure) =>
      hhmm == null ? null : _parseClock(hhmm, departure);

  static DateTime? _parseClock(String value, DateTime day) {
    final parts = value.split(':');
    if (parts.length != 2) return null;
    final h = int.tryParse(parts[0]), m = int.tryParse(parts[1]);
    if (h == null || m == null) return null;
    return DateTime(day.year, day.month, day.day, h, m);
  }

  static String _hhmm(DateTime t) =>
      '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';
}
