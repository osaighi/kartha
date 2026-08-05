/// A [RoutingPort] backed by a self-hosted Valhalla.
///
/// The capability declaration below is Spike B's measurement turned into
/// executable form. In particular **`timeDependent` is absent**: Valhalla
/// accepts `date_time` and does nothing with it without traffic data — ten
/// trips, identical routes *and* identical durations. Declaring it would be a
/// lie that the planner would act on.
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

class ValhallaRouting extends RoutingPort {
  ValhallaRouting({
    Uri? baseUrl,
    this.userAgent = 'kartha/0.1 (open source navigation)',
    HttpClient? client,
  })  : baseUrl = baseUrl ?? Uri.parse('http://localhost:8002'),
        _client = (client ?? HttpClient())
          ..connectionTimeout = const Duration(seconds: 10);

  final Uri baseUrl;

  /// Identifies us to the server.
  ///
  /// Irrelevant against our own instance, and basic courtesy against the
  /// FOSSGIS community server, which is volunteer-funded and rate-limits
  /// anonymous traffic. The same rule the Nominatim client already follows.
  final String userAgent;
  final HttpClient _client;

  @override
  String get name => 'valhalla';

  @override
  Set<RoutingCapability> get capabilities => const {
        RoutingCapability.tollControl,
        RoutingCapability.highwayControl,
        RoutingCapability.alternates,
        RoutingCapability.avoidPolygons,
        RoutingCapability.isochrone,
        // Deliberately NOT timeDependent — see the library note.
      };

  @override
  Future<RoutingResult> route(RouteRequest request) async {
    final missing = checkCapabilities(request);
    if (missing != null) return missing;

    final costing = _costingFor(request.profile);
    if (costing == null) {
      return const CapabilityMissing({RoutingCapability.evProfile});
    }

    final options = <String, dynamic>{
      if (request.avoidTolls) 'use_tolls': 0,
      if (request.avoidHighways) 'use_highways': 0,
    };

    final body = <String, dynamic>{
      'locations': [
        _location(request.origin),
        ...request.via.map(_location),
        _location(request.destination),
      ],
      'costing': costing,
      if (options.isNotEmpty) 'costing_options': {costing: options},
      if (request.alternates > 0) 'alternates': request.alternates,
      // Note the coordinate order: locations are {lat, lon} objects while
      // exclude_polygons takes [lon, lat] arrays. Silent, and easy to get
      // backwards — Spike B lost a run to it.
      if (request.excludeAreas.isNotEmpty)
        'exclude_polygons': [
          for (final ring in request.excludeAreas)
            [for (final p in ring) [p.lng, p.lat]],
        ],
      'directions_options': {'units': 'kilometers'},
    };

    late final Map<String, dynamic> json;
    try {
      json = await _post('/route', body);
    } on _ValhallaError catch (e) {
      // 442 is Valhalla's "no path could be found", which is a routing answer
      // rather than a failure. Spike B saw it on 3 of 10 trips for trucks, and
      // it was right every time.
      if (e.code == 442) return NoRouteFound(e.message);
      return RoutingFailed('valhalla ${e.status}: ${e.message}');
    } catch (e) {
      return RoutingFailed('$e');
    }

    final candidates = <RouteCandidate>[
      _candidate(json['trip'] as Map<String, dynamic>, 'primary'),
      for (final (i, alt) in ((json['alternates'] as List?) ?? []).indexed)
        _candidate(
          (alt as Map<String, dynamic>)['trip'] as Map<String, dynamic>,
          'alternate-${i + 1}',
        ),
    ];
    return RoutesFound(candidates);
  }

  RouteCandidate _candidate(Map<String, dynamic> trip, String label) {
    final summary = trip['summary'] as Map<String, dynamic>;
    final geometry = <LatLng>[];
    for (final leg in (trip['legs'] as List).cast<Map<String, dynamic>>()) {
      geometry.addAll(decodePolyline6(leg['shape'] as String));
    }
    return RouteCandidate(
      // Valhalla reports kilometres when units are kilometres.
      distanceMetres: (summary['length'] as num).toDouble() * 1000,
      duration: Duration(seconds: (summary['time'] as num).round()),
      geometry: geometry,
      hasToll: summary['has_toll'] == true,
      hasHighway: summary['has_highway'] == true,
      hasFerry: summary['has_ferry'] == true,
      label: label,
      raw: trip,
    );
  }

  Map<String, dynamic> _location(LatLng p) => {'lat': p.lat, 'lon': p.lng};

  static String? _costingFor(VehicleProfile profile) => switch (profile) {
        VehicleProfile.car => 'auto',
        VehicleProfile.truck => 'truck',
        VehicleProfile.motorcycle => 'motorcycle',
        VehicleProfile.scooter => 'motor_scooter',
        VehicleProfile.bicycle => 'bicycle',
        VehicleProfile.pedestrian => 'pedestrian',
        VehicleProfile.bus => 'bus',
        // Valhalla has no motorhome costing; truck is the closest honest
        // approximation, but pretending would hide a real difference in
        // height and weight restrictions.
        VehicleProfile.motorhome => null,
      };

  Future<Map<String, dynamic>> _post(String path, Object body) async {
    final req = await _client.postUrl(baseUrl.resolve(path));
    req.headers.contentType = ContentType.json;
    req.headers.set(HttpHeaders.userAgentHeader, userAgent);
    req.write(jsonEncode(body));
    final res = await req.close().timeout(const Duration(seconds: 20));
    final text = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
    final json = jsonDecode(text) as Map<String, dynamic>;
    if (res.statusCode >= 400) {
      throw _ValhallaError(
        res.statusCode,
        (json['error_code'] as num?)?.toInt(),
        json['error'] as String? ?? text,
      );
    }
    return json;
  }

  void close() => _client.close(force: true);
}

class _ValhallaError implements Exception {
  _ValhallaError(this.status, this.code, this.message);
  final int status;
  final int? code;
  final String message;
}

/// Valhalla encodes route shape as a polyline with precision 6.
List<LatLng> decodePolyline6(String encoded) {
  final out = <LatLng>[];
  var index = 0, lat = 0, lng = 0;
  while (index < encoded.length) {
    for (var isLat = 0; isLat < 2; isLat++) {
      var shift = 0, result = 0, byte;
      do {
        byte = encoded.codeUnitAt(index++) - 63;
        result |= (byte & 0x1f) << shift;
        shift += 5;
      } while (byte >= 0x20);
      final delta = (result & 1) != 0 ? ~(result >> 1) : (result >> 1);
      if (isLat == 0) {
        lat += delta;
      } else {
        lng += delta;
      }
    }
    out.add(LatLng(lat / 1e6, lng / 1e6));
  }
  return out;
}
