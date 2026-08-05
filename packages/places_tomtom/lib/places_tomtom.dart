/// [PlacesPort] backed by TomTom Search.
///
/// Chosen for one endpoint: `searchAlongRoute`, which takes the route itself
/// and returns POIs with the **detour time each one costs**. That figure is
/// what makes « un café avec parking » answerable — ranking by straight-line
/// proximity picks places across a central reservation.
library;

/// No request may hang forever.
///
/// HttpClient defaults to no connection timeout, and its idle timeout only
/// covers pooled sockets — a connection that opens and then goes quiet, which
/// is the ordinary failure of a phone losing signal in a tunnel, waits for
/// ever. In the app that left _busy stuck true, every control disabled and the
/// status frozen mid-word, with no way out but killing it. At the wheel.


import 'dart:convert';
import 'dart:io';

import 'package:kartha_core/kartha_core.dart';

class TomTomPlaces extends PlacesPort {
  TomTomPlaces({required this.apiKey, Uri? baseUrl, HttpClient? client})
      : baseUrl = baseUrl ?? Uri.parse('https://api.tomtom.com'),
        _client = (client ?? HttpClient())
          ..connectionTimeout = const Duration(seconds: 10);

  final String apiKey;
  final Uri baseUrl;
  final HttpClient _client;

  @override
  String get name => 'tomtom-search';

  /// The API caps the route it will accept, so the polyline is decimated.
  /// Corridor search does not need every vertex — it needs the shape.
  static const int _maxRoutePoints = 100;

  @override
  Future<List<Poi>> searchAlongRoute(PoiQuery query, List<LatLng> route) async {
    if (route.length < 2) return const [];

    final step = (route.length / _maxRoutePoints).ceil().clamp(1, route.length);
    final decimated = [
      for (var i = 0; i < route.length; i += step) route[i],
      route.last,
    ];

    final uri = baseUrl
        .resolve('/search/2/searchAlongRoute/${Uri.encodeComponent(_terms(query))}.json')
        .replace(queryParameters: {
      'key': apiKey,
      'maxDetourTime': '${query.maxDetour.inSeconds}',
      'limit': '${query.limit}',
      'language': 'fr-FR',
      'openingHours': 'nextSevenDays',
    });

    final body = jsonEncode({
      'route': {
        'points': [
          for (final p in decimated) {'lat': p.lat, 'lon': p.lng},
        ],
      },
    });

    try {
      final json = await _post(uri, body);
      return _results(json);
    } catch (_) {
      // A failed corridor search must not take the trip down with it: the
      // caller reports an unhonoured stop and still delivers the route.
      return const [];
    }
  }

  @override
  Future<List<Poi>> searchNear(PoiQuery query, LatLng centre) async {
    final uri = baseUrl
        .resolve('/search/2/poiSearch/${Uri.encodeComponent(_terms(query))}.json')
        .replace(queryParameters: {
      'key': apiKey,
      'lat': '${centre.lat}',
      'lon': '${centre.lng}',
      'radius': '15000',
      'limit': '${query.limit}',
      'language': 'fr-FR',
      // Opening hours are free here, and for a timed stop they matter more
      // than any quality score we could not obtain: an excellent restaurant
      // shut on a Monday is worth nothing.
      'openingHours': 'nextSevenDays',
    });

    try {
      final json = await _get(uri);
      return _results(json);
    } catch (_) {
      return const [];
    }
  }

  @override
  Future<List<Poi>> suggest(String query, {LatLng? near}) async {
    if (query.trim().length < 3) return const [];

    // Both spellings, because TomTom tokenises the digit: "Les 2 Alpes"
    // matches shops called "Les 2 Terrasses" and never reaches the resort,
    // which it indexes as "Les Deux-Alpes". Measured from Nice, the digit
    // form returns nothing but local businesses.
    final variants = _numeralVariants(query);
    final batches =
        await Future.wait(variants.map((q) => _suggestOnce(q, near)));

    final seen = <String>{};
    final merged = <_Ranked>[];
    for (final batch in batches) {
      for (final ranked in batch) {
        // Same place from both spellings, or a chain with several branches at
        // one address: coordinates are the identity here, not the name.
        final key = '${ranked.poi.position.lat.toStringAsFixed(4)},'
            '${ranked.poi.position.lng.toStringAsFixed(4)}';
        if (seen.add(key)) merged.add(ranked);
      }
    }

    // A town before a shop. Someone naming a destination in a navigation app
    // means the place, and TomTom ranks a café half a kilometre away above a
    // resort two hundred kilometres away because proximity dominates its
    // score. That ordering is right for "boulangerie" and wrong for a name.
    merged.sort((a, b) {
      if (a.isPlace != b.isPlace) return a.isPlace ? -1 : 1;
      return b.score.compareTo(a.score);
    });
    return [for (final r in merged.take(6)) r.poi];
  }

  Future<List<_Ranked>> _suggestOnce(String query, LatLng? near) async {
    final uri = baseUrl
        .resolve('/search/2/search/${Uri.encodeComponent(query)}.json')
        .replace(queryParameters: {
      'key': apiKey,
      'typeahead': 'true',
      'limit': '6',
      'language': 'fr-FR',
      if (near != null) ...{
        'lat': '${near.lat}',
        'lon': '${near.lng}',
      },
      // No radius. It reads like a bias and behaves like a filter: with
      // radius=150000 set from Nice, "Les Deux Alpes" returned three local
      // restaurants and not the resort, which sits 172 km out. Removing it
      // puts the resort first. lat/lon alone still bias the ranking.
    });

    try {
      return _ranked(await _get(uri));
    } catch (_) {
      return const [];
    }
  }

  /// French toponyms spell their numbers: Les Deux-Alpes, Trois-Rivières.
  /// People type the digit. Only small numbers, and only standing alone, so
  /// "Route 66" and house numbers are left as they are.
  static List<String> _numeralVariants(String query) {
    const words = {
      '1': 'Un', '2': 'Deux', '3': 'Trois', '4': 'Quatre', '5': 'Cinq',
      '6': 'Six', '7': 'Sept', '8': 'Huit', '9': 'Neuf', '10': 'Dix',
    };
    final swapped = query.replaceAllMapped(
      RegExp(r'(?<![\w])(10|[1-9])(?![\w])'),
      (m) => words[m[1]]!,
    );
    return swapped == query ? [query] : [query, swapped];
  }

  /// The category plus its filters as search terms.
  ///
  /// Filters go in as free text, which narrows rather than guarantees: nothing
  /// checks that the café returned actually has parking. Saying so here is
  /// better than a `parking: true` field that would imply verification.
  String _terms(PoiQuery query) =>
      [_frenchTerm(query.category), ...query.filters].join(' ');

  /// The vocabulary is English tokens; search works better in the user's
  /// language and country.
  static String _frenchTerm(String category) => switch (category) {
        'cafe' => 'café',
        'fuel' => 'station-service',
        'ev_charger' => 'borne de recharge',
        'supermarket' => 'supermarché',
        'pharmacy' => 'pharmacie',
        'parcel_locker' => 'point relais',
        'bakery' => 'boulangerie',
        'hospital' => 'hôpital',
        'toilets' => 'toilettes',
        'hotel' => 'hôtel',
        'parking' => 'parking',
        'restaurant' => 'restaurant',
        'atm' => 'distributeur',
        'school' => 'école',
        _ => category,
      };

  /// A result with what is needed to order it: whether it is a place rather
  /// than a business, and the provider's own confidence.
  static List<_Ranked> _ranked(Map<String, dynamic> json) {
    final pois = _results(json);
    final raw = (json['results'] as List?) ?? const [];
    final out = <_Ranked>[];
    for (var i = 0; i < pois.length && i < raw.length; i++) {
      final r = (raw[i] as Map).cast<String, dynamic>();
      final type = r['type'] as String?;
      out.add(_Ranked(
        pois[i],
        // Geography is a town, a region or a resort; Street is an address in
        // one. Both are places you drive to. POI is a business.
        isPlace: type == 'Geography' || type == 'Street',
        score: ((r['score'] as num?) ?? 0).toDouble(),
      ));
    }
    return out;
  }

  static List<Poi> _results(Map<String, dynamic> json) {
    final out = <Poi>[];
    for (final raw in ((json['results'] as List?) ?? const [])) {
      final r = (raw as Map).cast<String, dynamic>();
      final position = (r['position'] as Map?)?.cast<String, dynamic>();
      if (position == null) continue;
      final poi = (r['poi'] as Map?)?.cast<String, dynamic>();
      final address = (r['address'] as Map?)?.cast<String, dynamic>();

      out.add(Poi(
        name: poi?['name'] as String? ??
            address?['freeformAddress'] as String? ??
            'sans nom',
        position: LatLng(
          (position['lat'] as num).toDouble(),
          (position['lon'] as num).toDouble(),
        ),
        // Absent on a plain nearby search, where there is no route to detour
        // from.
        detour: Duration(seconds: ((r['detourTime'] as num?) ?? 0).round()),
        address: address?['freeformAddress'] as String?,
        categories: [
          for (final c in ((poi?['categories'] as List?) ?? const []))
            c as String,
        ],
        openingHours: _hours(poi),
      ));
    }
    // Only sort when detours are meaningful; a text search returns them all
    // zero and sorting would discard the provider's relevance ranking.
    if (out.any((p) => p.detour > Duration.zero)) {
      out.sort((a, b) => a.detour.compareTo(b.detour));
    }
    return out;
  }

  /// TomTom gives dated ranges rather than a weekly pattern, which is exactly
  /// what a stop at a known instant needs — no recurrence rules to evaluate.
  static List<OpeningRange> _hours(Map<String, dynamic>? poi) {
    final raw = (poi?['openingHours'] as Map?)?.cast<String, dynamic>();
    final ranges = (raw?['timeRanges'] as List?) ?? const [];
    final out = <OpeningRange>[];
    for (final r in ranges) {
      final from = _instant((r as Map)['startTime']);
      final to = _instant(r['endTime']);
      if (from != null && to != null && to.isAfter(from)) {
        out.add(OpeningRange(from, to));
      }
    }
    return out;
  }

  static DateTime? _instant(Object? raw) {
    final m = (raw as Map?)?.cast<String, dynamic>();
    final date = m?['date'] as String?;
    if (date == null) return null;
    final parts = date.split('-');
    if (parts.length != 3) return null;
    return DateTime(
      int.parse(parts[0]),
      int.parse(parts[1]),
      int.parse(parts[2]),
      (m?['hour'] as num?)?.toInt() ?? 0,
      (m?['minute'] as num?)?.toInt() ?? 0,
    );
  }

  Future<Map<String, dynamic>> _post(Uri uri, String body) async {
    final req = await _client.postUrl(uri);
    req.headers.contentType = ContentType.json;
    req.write(body);
    final res = await req.close().timeout(const Duration(seconds: 15));
    final text = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
    if (res.statusCode >= 400) {
      throw HttpException('tomtom search ${res.statusCode}: $text');
    }
    return jsonDecode(text) as Map<String, dynamic>;
  }

  Future<Map<String, dynamic>> _get(Uri uri) async {
    final req = await _client.getUrl(uri);
    final res = await req.close();
    final text = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
    if (res.statusCode >= 400) {
      throw HttpException('tomtom search ${res.statusCode}: $text');
    }
    return jsonDecode(text) as Map<String, dynamic>;
  }

  void close() => _client.close(force: true);
}

/// Ordering metadata for a suggestion, kept out of [Poi] because it is a
/// property of this provider's response rather than of the place.
class _Ranked {
  const _Ranked(this.poi, {required this.isPlace, required this.score});
  final Poi poi;
  final bool isPlace;
  final double score;
}
