/// Finding places, including the ones that only make sense along a route.
///
/// The seam the wedge feature was missing. « Un café avec parking » is parsed
/// correctly by the model and then has nowhere to go: geocoding a category
/// string returns some café in the city centre, not one on the way. What is
/// needed is a corridor search — POIs near the route, ranked by what the
/// detour actually costs.
library;

import '../routing/routing_port.dart';

/// One period during which a place is open.
class OpeningRange {
  const OpeningRange(this.from, this.to);
  final DateTime from;
  final DateTime to;

  bool contains(DateTime t) => !t.isBefore(from) && t.isBefore(to);
}

/// How confident we are that a place will be open when the driver arrives.
///
/// Three states, not two. "We do not know" is not "closed": a provider without
/// hours for a village restaurant is common, and excluding it would leave the
/// driver with nothing on half the routes in rural France.
enum OpenAtTime { open, closed, unknown }

/// A candidate place, with the price of stopping there.
class Poi {
  const Poi({
    required this.name,
    required this.position,
    required this.detour,
    this.address,
    this.categories = const [],
    this.openingHours = const [],
  });

  final String name;
  final LatLng position;

  /// Extra travel time to include this stop, as reported by the provider.
  /// Given rather than estimated, which is what makes ranking honest.
  final Duration detour;

  final String? address;
  final List<String> categories;

  /// Known opening periods. Empty means the provider gave none, which is
  /// [OpenAtTime.unknown] rather than closed.
  final List<OpeningRange> openingHours;

  OpenAtTime openAt(DateTime when) {
    if (openingHours.isEmpty) return OpenAtTime.unknown;
    return openingHours.any((r) => r.contains(when))
        ? OpenAtTime.open
        : OpenAtTime.closed;
  }
}

/// What a corridor search needs to know.
class PoiQuery {
  const PoiQuery({
    required this.category,
    this.filters = const {},
    this.limit = 5,
    this.maxDetour = const Duration(minutes: 10),
  });

  /// A category token from the closed vocabulary: `cafe`, `fuel`…
  final String category;

  /// Qualifiers such as `parking` or `open_now`.
  ///
  /// Passed to the provider as free text, which is a real limitation: a
  /// provider that does not understand "parking" will quietly return cafés
  /// without one. Results are not verified against the filter, so this narrows
  /// rather than guarantees.
  final Set<String> filters;

  final int limit;

  /// Beyond this, a stop stops being "on the way".
  final Duration maxDetour;
}

abstract class PlacesPort {
  String get name;

  /// POIs along [route], ranked by ascending detour.
  ///
  /// Empty when nothing matches within [PoiQuery.maxDetour] — a real answer,
  /// and one the caller must relay rather than silently dropping the stop.
  Future<List<Poi>> searchAlongRoute(PoiQuery query, List<LatLng> route);

  /// POIs near a point, for when there is no route yet — a category used as
  /// the destination rather than as a stop.
  Future<List<Poi>> searchNear(PoiQuery query, LatLng centre);

  /// Free-text search for a destination the driver is typing.
  ///
  /// Deliberately separate from the category searches: someone typing a name
  /// already knows what they want, so this must not go through the intent
  /// model. Sending « Gare Saint-Charles » to an LLM to be told it is a named
  /// place is latency spent to learn nothing.
  Future<List<Poi>> suggest(String query, {LatLng? near}) async => const [];
}
