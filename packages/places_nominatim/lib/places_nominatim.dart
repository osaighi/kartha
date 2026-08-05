/// Geocoding via OpenStreetMap Nominatim.
///
/// Nominatim's usage policy caps automated use at 1 request/second and requires
/// an identifying User-Agent. This client honours both: a public instance
/// abused by a client that ignores them gets blocked, and the whole project
/// depends on OSM goodwill.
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

class GeocodeResult {
  const GeocodeResult(this.point, this.displayName);
  final LatLng point;
  final String displayName;
}

class Nominatim {
  Nominatim({
    Uri? baseUrl,
    this.userAgent = 'kartha/0.1 (https://github.com/kartha)',
    HttpClient? client,
  })  : baseUrl = baseUrl ?? Uri.parse('https://nominatim.openstreetmap.org'),
        _client = (client ?? HttpClient())
          ..connectionTimeout = const Duration(seconds: 10);

  final Uri baseUrl;
  final String userAgent;
  final HttpClient _client;
  DateTime _lastCall = DateTime.fromMillisecondsSinceEpoch(0);

  /// Best match for [query], or null when nothing was found.
  Future<GeocodeResult?> geocode(String query, {LatLng? near}) async {
    await _rateLimit();

    final uri = baseUrl.resolve('/search').replace(queryParameters: {
      'q': query,
      'format': 'jsonv2',
      'limit': '1',
      'accept-language': 'fr',
      if (near != null)
        // Bias towards the user without hard-excluding better matches.
        'viewbox': '${near.lng - 1},${near.lat + 1},${near.lng + 1},${near.lat - 1}',
    });

    final req = await _client.getUrl(uri);
    req.headers.set(HttpHeaders.userAgentHeader, userAgent);
    final res = await req.close().timeout(const Duration(seconds: 15));
    final body = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 15));
    if (res.statusCode >= 400) {
      throw HttpException('nominatim ${res.statusCode}: $body');
    }

    final list = jsonDecode(body) as List;
    if (list.isEmpty) return null;
    final hit = (list.first as Map).cast<String, dynamic>();
    return GeocodeResult(
      LatLng(double.parse(hit['lat'] as String), double.parse(hit['lon'] as String)),
      hit['display_name'] as String? ?? query,
    );
  }

  /// A short place name for a point — the town or village, for a spoken trip
  /// briefing that says "un ralentissement vers Antibes" rather than "dans
  /// 23 km". Null when nothing sensible comes back.
  Future<String?> reverseTown(LatLng at) async {
    await _rateLimit();
    final uri = baseUrl.resolve('/reverse').replace(
      queryParameters: {
        'lat': '${at.lat}',
        'lon': '${at.lng}',
        'format': 'jsonv2',
        'accept-language': 'fr',
        // City level: a house number would be noise in "vers X".
        'zoom': '10',
      },
    );
    try {
      final req = await _client.getUrl(uri);
      req.headers.set(HttpHeaders.userAgentHeader, userAgent);
      final res = await req.close().timeout(const Duration(seconds: 10));
      final body = await res
          .transform(utf8.decoder)
          .join()
          .timeout(const Duration(seconds: 10));
      if (res.statusCode >= 400) return null;
      final j = (jsonDecode(body) as Map).cast<String, dynamic>();
      final a = (j['address'] as Map?)?.cast<String, dynamic>();
      return (a?['village'] ??
              a?['town'] ??
              a?['city'] ??
              a?['municipality'] ??
              a?['county'])
          as String?;
    } catch (_) {
      return null;
    }
  }

  Future<void> _rateLimit() async {
    final since = DateTime.now().difference(_lastCall);
    if (since < const Duration(seconds: 1)) {
      await Future<void>.delayed(const Duration(seconds: 1) - since);
    }
    _lastCall = DateTime.now();
  }

  void close() => _client.close(force: true);
}
