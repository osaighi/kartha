/// A [RoutingPort] backed by the TomTom Routing API.
///
/// This adapter exists for one reason: **`arriveBefore`**. A self-hosted
/// Valhalla has no traffic data, so `date_time` does nothing (Spike B) and a
/// deadline cannot be assessed. TomTom applies its historical traffic database
/// when `departAt` is in the future — "typical road speeds for that day of the
/// week and time of day" — and supports `arriveAt` directly.
///
/// It also returns free-flow and historical travel times side by side with
/// `computeTravelTimeFor=all`, which is what lets a deadline be answered as a
/// band rather than a false precision. See `DeadlineAssessment`.
///
/// **This is the one part of Kartha that is not open.** TomTom's data is not
/// redistributable, so each deployment needs its own key, and the feature
/// degrades to unavailable without one. That is a deliberate, documented
/// exception to the project's "no proprietary lock-in" principle, not an
/// oversight — it is the price of answering deadline questions at all.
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

class TomTomRouting extends RoutingPort {
  TomTomRouting({required this.apiKey, Uri? baseUrl, HttpClient? client})
      : baseUrl = baseUrl ?? Uri.parse('https://api.tomtom.com'),
        _client = (client ?? HttpClient())
          ..connectionTimeout = const Duration(seconds: 10);

  final String apiKey;
  final Uri baseUrl;
  final HttpClient _client;

  @override
  String get name => 'tomtom';

  @override
  Set<RoutingCapability> get capabilities => const {
        RoutingCapability.timeDependent,
        RoutingCapability.arriveBy,
        RoutingCapability.liveTraffic,
        RoutingCapability.tollControl,
        RoutingCapability.highwayControl,
        RoutingCapability.alternates,
      };

  @override
  Future<RoutingResult> route(RouteRequest request) async {
    final missing = checkCapabilities(request);
    if (missing != null) return missing;

    final travelMode = _travelModeFor(request.profile);
    if (travelMode == null) {
      return const CapabilityMissing({RoutingCapability.evProfile});
    }

    final points = [
      request.origin,
      ...request.via,
      request.destination,
    ].map((p) => '${p.lat},${p.lng}').join(':');

    final avoid = <String>[
      if (request.avoidTolls) 'tollRoads',
      if (request.avoidHighways) 'motorways',
    ];

    final query = <String, dynamic>{
      'key': apiKey,
      'travelMode': travelMode,
      'computeTravelTimeFor': 'all',
      // Locates incidents on our own geometry, which is what makes both the
      // departure-time warning and a local bypass possible. Verified available
      // on the free tier.
      // Multiple sectionType values are repeated, not comma-joined. tollRoad so
      // the route can honestly say whether it has a toll — without it every
      // route read "sans péage", including ones that clearly had one.
      'sectionType': ['traffic', 'speedLimit', 'lanes', 'tollRoad'],
      // Turn-by-turn instructions, already phrased in French by the provider.
      // Its wording handles street-name articles and elision, which a template
      // gets wrong in French more often than right.
      'instructionsType': 'text',
      'language': 'fr-FR',
      'routeType': 'fastest',
      // Explicit rather than relying on the default: without live traffic the
      // route carries no TRAFFIC sections, and then the spoken incident
      // warning has nothing to announce. This is what makes "il y a un
      // accident, on continue ou on contourne ?" possible at all.
      'traffic': 'true',
      if (avoid.isNotEmpty) 'avoid': avoid,
      if (request.alternates > 0) 'maxAlternatives': '${request.alternates}',
      // departAt and arriveAt are mutually exclusive: each is derived from the
      // other, so sending both is rejected by the API.
      if (request.arriveBy != null)
        'arriveAt': _iso(request.arriveBy!)
      else if (request.departAt != null)
        'departAt': _iso(request.departAt!),
      // Snap the start to the road the car is pointed down, not merely the
      // nearest one, when a heading is known.
      if (request.heading != null) 'vehicleHeading': '${request.heading}',
    };

    final uri = baseUrl
        .resolve('/routing/1/calculateRoute/$points/json')
        .replace(queryParameters: query);

    late final Map<String, dynamic> json;
    try {
      json = await _get(uri);
    } on _TomTomError catch (e) {
      if (e.code == 'NO_ROUTE_FOUND' || e.status == 404) {
        return NoRouteFound(e.message);
      }
      return RoutingFailed('tomtom ${e.status} ${e.code ?? ''}: ${e.message}');
    } catch (e) {
      return RoutingFailed('$e');
    }

    final routes = (json['routes'] as List?) ?? const [];
    if (routes.isEmpty) return const NoRouteFound('empty routes array');

    return RoutesFound([
      for (final (i, r) in routes.indexed)
        _candidate(
          (r as Map).cast<String, dynamic>(),
          i == 0 ? 'primary' : 'alternate-$i',
        ),
    ]);
  }

  RouteCandidate _candidate(Map<String, dynamic> route, String label) {
    final summary = (route['summary'] as Map).cast<String, dynamic>();

    Duration? seconds(String key) {
      final value = summary[key];
      return value is num ? Duration(seconds: value.round()) : null;
    }

    final geometry = <LatLng>[];
    for (final leg in ((route['legs'] as List?) ?? const [])) {
      for (final p in (((leg as Map)['points'] as List?) ?? const [])) {
        final point = (p as Map).cast<String, dynamic>();
        geometry.add(LatLng(
          (point['latitude'] as num).toDouble(),
          (point['longitude'] as num).toDouble(),
        ));
      }
    }

    return RouteCandidate(
      incidents: _incidents(route),
      maneuvers: _maneuvers(route),
      speedLimits: _speedLimits(route),
      laneSections: _lanes(route),
      distanceMetres: (summary['lengthInMeters'] as num).toDouble(),
      duration: seconds('travelTimeInSeconds') ?? Duration.zero,
      durationNoTraffic: seconds('noTrafficTravelTimeInSeconds'),
      durationHistoricTraffic: seconds('historicTrafficTravelTimeInSeconds'),
      geometry: geometry,
      // Measured from the TOLL_ROAD sections we now request, not inferred from
      // the avoid flag: a "sans péage" request that could not be honoured still
      // returns a tolled road, and the label must say so.
      hasToll: _hasToll(route),
      label: label,
      raw: route,
    );
  }

  /// Whether the route uses a toll road, from its TOLL_ROAD sections.
  static bool _hasToll(Map<String, dynamic> route) {
    for (final raw in ((route['sections'] as List?) ?? const [])) {
      if ((raw as Map)['sectionType'] == 'TOLL_ROAD') return true;
    }
    return false;
  }

  /// TRAFFIC sections carry one incident each, already indexed against the
  /// route geometry we just parsed.
  static List<RouteIncident> _incidents(Map<String, dynamic> route) {
    final out = <RouteIncident>[];
    for (final raw in ((route['sections'] as List?) ?? const [])) {
      final s = (raw as Map).cast<String, dynamic>();
      if (s['sectionType'] != 'TRAFFIC') continue;
      final speed = s['effectiveSpeedInKmh'];
      out.add(RouteIncident(
        kind: _kindOf(s['simpleCategory'] as String?),
        fromIndex: (s['startPointIndex'] as num?)?.toInt() ?? 0,
        toIndex: (s['endPointIndex'] as num?)?.toInt() ?? 0,
        delay: Duration(seconds: (s['delayInSeconds'] as num?)?.round() ?? 0),
        effectiveSpeedKmh: speed is num ? speed.toDouble() : null,
        description: s['simpleCategory'] as String?,
      ));
    }
    return out;
  }

  static List<Maneuver> _maneuvers(Map<String, dynamic> route) {
    final guidance = (route['guidance'] as Map?)?.cast<String, dynamic>();
    final instructions = (guidance?['instructions'] as List?) ?? const [];
    return [
      for (final raw in instructions)
        () {
          final i = (raw as Map).cast<String, dynamic>();
          final point = (i['point'] as Map?)?.cast<String, dynamic>();
          return Maneuver(
            offsetMetres: ((i['routeOffsetInMeters'] as num?) ?? 0).toDouble(),
            kind: _maneuverKind(i['maneuver'] as String?),
            point: point == null
                ? const LatLng(0, 0)
                : LatLng((point['latitude'] as num).toDouble(),
                    (point['longitude'] as num).toDouble()),
            street: i['street'] as String?,
            message: i['message'] as String?,
            exit: i['exitNumber']?.toString(),
            signpost: i['signpostText'] as String?,
            roadNumbers: [
              for (final n in (i['roadNumbers'] as List?) ?? const [])
                n.toString(),
            ],
          );
        }(),
    ];
  }

  static ManeuverKind _maneuverKind(String? raw) => switch (raw) {
        'WAYPOINT_REACHED' => ManeuverKind.waypoint,
        'DEPART' => ManeuverKind.depart,
        'ARRIVE' || 'ARRIVE_LEFT' || 'ARRIVE_RIGHT' => ManeuverKind.arrive,
        'TURN_LEFT' => ManeuverKind.turnLeft,
        'TURN_RIGHT' => ManeuverKind.turnRight,
        'BEAR_LEFT' || 'KEEP_LEFT' => ManeuverKind.slightLeft,
        'BEAR_RIGHT' || 'KEEP_RIGHT' => ManeuverKind.slightRight,
        'SHARP_LEFT' => ManeuverKind.sharpLeft,
        'SHARP_RIGHT' => ManeuverKind.sharpRight,
        'STRAIGHT' || 'FOLLOW' => ManeuverKind.straight,
        'MAKE_UTURN' => ManeuverKind.uTurn,
        'MOTORWAY_EXIT_LEFT' || 'MOTORWAY_EXIT_RIGHT' || 'TAKE_EXIT' =>
          ManeuverKind.exit,
        'ROUNDABOUT_LEFT' || 'ROUNDABOUT_RIGHT' || 'ROUNDABOUT_CROSS' ||
        'ROUNDABOUT_BACK' =>
          ManeuverKind.roundabout,
        'TRY_TO_KEEP_LEFT' || 'TRY_TO_KEEP_RIGHT' || 'ENTER_MOTORWAY' =>
          ManeuverKind.merge,
        _ => ManeuverKind.other,
      };

  static List<SpeedLimitSection> _speedLimits(Map<String, dynamic> route) => [
        for (final raw in ((route['sections'] as List?) ?? const []))
          if ((raw as Map)['sectionType'] == 'SPEED_LIMIT' &&
              raw['maxSpeedLimitInKmh'] != null)
            SpeedLimitSection(
              fromIndex: (raw['startPointIndex'] as num?)?.toInt() ?? 0,
              toIndex: (raw['endPointIndex'] as num?)?.toInt() ?? 0,
              kmh: (raw['maxSpeedLimitInKmh'] as num).round(),
            ),
      ];

  static List<LaneSection> _lanes(Map<String, dynamic> route) => [
        for (final raw in ((route['sections'] as List?) ?? const []))
          if ((raw as Map)['sectionType'] == 'LANES')
            LaneSection(
              fromIndex: (raw['startPointIndex'] as num?)?.toInt() ?? 0,
              toIndex: (raw['endPointIndex'] as num?)?.toInt() ?? 0,
              lanes: [
                for (final l in ((raw['lanes'] as List?) ?? const []))
                  Lane(
                    directions: [
                      for (final d in (((l as Map)['directions'] as List?) ?? const []))
                        d as String,
                    ],
                    // `follow` names the direction to take; its presence is
                    // what marks a lane as one to be in.
                    follow: l['follow'] != null,
                  ),
              ],
            ),
      ];

  static IncidentKind _kindOf(String? category) => switch (category) {
        'ACCIDENT' => IncidentKind.accident,
        'ROAD_WORK' => IncidentKind.roadWorks,
        'ROAD_CLOSURE' => IncidentKind.closure,
        'JAM' => IncidentKind.congestion,
        'RAIN' || 'ICE' || 'WIND' || 'FOG' => IncidentKind.weather,
        _ => IncidentKind.other,
      };

  static String? _travelModeFor(VehicleProfile profile) => switch (profile) {
        VehicleProfile.car => 'car',
        VehicleProfile.truck => 'truck',
        VehicleProfile.motorcycle => 'motorcycle',
        VehicleProfile.scooter => 'motorcycle',
        VehicleProfile.bus => 'bus',
        VehicleProfile.bicycle => 'bicycle',
        VehicleProfile.pedestrian => 'pedestrian',
        VehicleProfile.motorhome => null,
      };

  /// TomTom wants `YYYY-MM-DDTHH:MM:SS`, without a trailing `Z`.
  static String _iso(DateTime t) =>
      t.toIso8601String().split('.').first.replaceAll('Z', '');

  Future<Map<String, dynamic>> _get(Uri uri) async {
    final req = await _client.getUrl(uri);
    final res = await req.close().timeout(const Duration(seconds: 20));
    final text = await res.transform(utf8.decoder).join().timeout(const Duration(seconds: 20));
    final json = jsonDecode(text) as Map<String, dynamic>;
    if (res.statusCode >= 400) {
      final detail = (json['detailedError'] as Map?)?.cast<String, dynamic>();
      throw _TomTomError(
        res.statusCode,
        detail?['code'] as String?,
        detail?['message'] as String? ?? text,
      );
    }
    return json;
  }

  void close() => _client.close(force: true);
}

class _TomTomError implements Exception {
  _TomTomError(this.status, this.code, this.message);
  final int status;
  final String? code;
  final String message;
}
