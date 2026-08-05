/// Live tests against a self-hosted Valhalla. Skipped when none is running, so
/// the suite stays green on a machine without one — but they are real requests
/// when it is up, because a routing adapter tested only against fixtures is an
/// adapter tested against my assumptions about the provider.

import 'dart:io';

import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_routing_valhalla/routing_valhalla.dart';
import 'package:test/test.dart';

const _vieuxPort = LatLng(43.2951, 5.3745);
const _cassis = LatLng(43.2148, 5.5387);

Future<bool> _serverUp() async {
  try {
    final client = HttpClient()..connectionTimeout = const Duration(seconds: 2);
    final req = await client.getUrl(Uri.parse('http://localhost:8002/status'));
    final res = await req.close();
    await res.drain<void>();
    client.close();
    return res.statusCode == 200;
  } catch (_) {
    return false;
  }
}

void main() async {
  final up = await _serverUp();
  final skip = up ? null : 'no Valhalla on localhost:8002';

  test('declares no time dependence, because Spike B measured none', () {
    expect(
      ValhallaRouting().capabilities,
      isNot(contains(RoutingCapability.timeDependent)),
    );
  });

  test('refuses a deadline instead of silently ignoring it', () async {
    final result = await ValhallaRouting().route(RouteRequest(
      origin: _vieuxPort,
      destination: _cassis,
      arriveBy: DateTime(2026, 9, 15, 18),
    ));
    expect(result, isA<CapabilityMissing>());
    expect((result as CapabilityMissing).missing,
        contains(RoutingCapability.timeDependent));
  });

  test('has no motorhome costing, and says so', () async {
    final result = await ValhallaRouting().route(const RouteRequest(
      origin: _vieuxPort,
      destination: _cassis,
      profile: VehicleProfile.motorhome,
    ));
    expect(result, isA<CapabilityMissing>());
  });

  group('live', () {
    late ValhallaRouting valhalla;
    setUp(() => valhalla = ValhallaRouting());
    tearDown(() => valhalla.close());

    test('routes Vieux-Port to Cassis', () async {
      final result = await valhalla.route(
          const RouteRequest(origin: _vieuxPort, destination: _cassis));
      expect(result, isA<RoutesFound>());
      final route = (result as RoutesFound).candidates.single;
      expect(route.distanceMetres, closeTo(26000, 4000));
      expect(route.geometry.length, greaterThan(100));
      expect(route.duration.inMinutes, greaterThan(10));
    }, skip: skip);

    test('avoiding tolls changes the route and clears the toll flag', () async {
      // Spike B's oddity, now pinned: the default route through the
      // Prado-Carénage tunnel is tolled, longer AND slower than the free one.
      final tolled = await valhalla.route(
          const RouteRequest(origin: _vieuxPort, destination: _cassis));
      final free = await valhalla.route(const RouteRequest(
          origin: _vieuxPort, destination: _cassis, avoidTolls: true));

      final a = (tolled as RoutesFound).candidates.single;
      final b = (free as RoutesFound).candidates.single;

      expect(a.hasToll, isTrue);
      expect(b.hasToll, isFalse);
      expect(b.distanceMetres, lessThan(a.distanceMetres));
    }, skip: skip);

    // Added after finding the adapter DECLARED avoidPolygons while never
    // sending exclude_polygons — a capability claimed but not honoured, the
    // exact failure the port design exists to prevent, and mine this time.
    test('an exclusion box actually pushes the route away', () async {
      final plain = await valhalla.route(
          const RouteRequest(origin: _vieuxPort, destination: _cassis));
      final direct = (plain as RoutesFound).candidates.single;

      // A ~500 m box astride the middle of the route.
      final mid = direct.geometry[direct.geometry.length ~/ 2];
      const d = 0.0025;
      final avoided = await valhalla.route(RouteRequest(
        origin: _vieuxPort,
        destination: _cassis,
        excludeAreas: [
          [
            LatLng(mid.lat - d, mid.lng - d),
            LatLng(mid.lat - d, mid.lng + d),
            LatLng(mid.lat + d, mid.lng + d),
            LatLng(mid.lat + d, mid.lng - d),
            LatLng(mid.lat - d, mid.lng - d),
          ]
        ],
      ));

      expect(avoided, isA<RoutesFound>());
      final detoured = (avoided as RoutesFound).candidates.single;
      // Either it goes round — costing distance — or Valhalla says there is no
      // path. Coming back identical would mean the exclusion was ignored.
      expect(detoured.distanceMetres,
          isNot(closeTo(direct.distanceMetres, 50)));
    }, skip: skip);

    test('alternates come back genuinely different', () async {
      final result = await valhalla.route(const RouteRequest(
          origin: _vieuxPort, destination: _cassis, alternates: 2));
      final candidates = (result as RoutesFound).candidates;
      expect(candidates.length, greaterThan(1));
      expect(candidates.first.label, 'primary');
      expect(
        candidates[1].distanceMetres,
        isNot(closeTo(candidates.first.distanceMetres, 100)),
      );
    }, skip: skip);
  });
}
