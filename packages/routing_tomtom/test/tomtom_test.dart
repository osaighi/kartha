/// Two layers.
///
/// The offline tests replay a **real captured response** (`fixtures/`) through
/// a local stub server, so parsing and request construction are pinned without
/// spending quota. The live group runs against api.tomtom.com when
/// `TOMTOM_API_KEY` is set, and checks the one property no fixture can prove:
/// that the departure hour actually changes the answer. That property is the
/// entire reason this adapter exists — a self-hosted Valhalla returns identical
/// durations for every departure time.

import 'dart:convert';
import 'dart:io';

import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_routing_tomtom/routing_tomtom.dart';
import 'package:test/test.dart';

const _vieuxPort = LatLng(43.2951, 5.3745);
const _cassis = LatLng(43.2148, 5.5387);
const _nice = LatLng(43.7000, 7.2700);

final _fixture = jsonDecode(
  File('test/fixtures/marseille-cassis-departAt.json').readAsStringSync(),
) as Map<String, dynamic>;

/// Marseille to Avignon, captured with `instructionsType=text`. The older
/// fixture was taken without it and so carries no instructions at all, which
/// is how manoeuvre parsing went untested long enough for a copy-constructor
/// to drop the whole list on the floor.
final _guidanceFixture = jsonDecode(
  File('test/fixtures/marseille-avignon-guidance.json').readAsStringSync(),
) as Map<String, dynamic>;

Future<(TomTomRouting, List<Uri>)> _stubbed(Object body,
    {int status = 200}) async {
  final seen = <Uri>[];
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen((req) async {
    seen.add(req.uri);
    req.response.statusCode = status;
    req.response.headers.contentType = ContentType.json;
    req.response.write(jsonEncode(body));
    await req.response.close();
  });
  addTearDown(() => server.close(force: true));

  final tomtom = TomTomRouting(
    apiKey: 'test',
    baseUrl: Uri.parse('http://${server.address.host}:${server.port}'),
  );
  addTearDown(tomtom.close);
  return (tomtom, seen);
}

void main() {
  test('declares the time-dependent capabilities Valhalla lacks', () {
    final caps = TomTomRouting(apiKey: 'x').capabilities;
    expect(caps, contains(RoutingCapability.timeDependent));
    expect(caps, contains(RoutingCapability.arriveBy));
  });

  group('signage on a captured motorway route', () {
    test('carries the exit number, the signpost and the road numbers',
        () async {
      final (tomtom, _) = await _stubbed(_guidanceFixture);
      final result = await tomtom.route(
        const RouteRequest(origin: _vieuxPort, destination: _nice),
      );
      final route = (result as RoutesFound).candidates.first;

      expect(route.maneuvers, isNotEmpty,
          reason: 'instructions must survive parsing at all');

      final exit = route.maneuvers.firstWhere((m) => m.exit != null);
      // The A7 junction for Avignon-Nord. Asserting the actual values, not
      // merely non-null: a parser that reads the wrong field is still wrong.
      expect(exit.exit, '23');
      expect(exit.signpost, 'AVIGNON-NORD');
      expect(exit.roadNumbers, contains('D942'));

      // And road numbers on manoeuvres that are not exits, which is most of
      // a motorway drive.
      expect(
        route.maneuvers.where((m) => m.roadNumbers.contains('A7')),
        isNotEmpty,
      );
    });
  });

  group('a traffic incident on the route', () {
    // The one link in the spoken-warning chain that had no test: turning a
    // TomTom TRAFFIC section into a RouteIncident. The core already proves that
    // an incident becomes "Accident … on continue, on contourne ?"; this
    // proves an incident is produced in the first place, from a real-shaped
    // section injected into a real captured route.
    Map<String, dynamic> withTrafficSection() {
      final copy =
          jsonDecode(jsonEncode(_guidanceFixture)) as Map<String, dynamic>;
      final route = (copy['routes'] as List).first as Map<String, dynamic>;
      (route['sections'] as List).add({
        'sectionType': 'TRAFFIC',
        'simpleCategory': 'ACCIDENT',
        'startPointIndex': 10,
        'endPointIndex': 20,
        'delayInSeconds': 480,
        'effectiveSpeedInKmh': 15,
      });
      return copy;
    }

    test('becomes an incident the warning can speak', () async {
      final (tomtom, _) = await _stubbed(withTrafficSection());
      final result = await tomtom.route(
        const RouteRequest(origin: _vieuxPort, destination: _nice),
      );
      final candidate = (result as RoutesFound).candidates.first;

      expect(candidate.incidents, isNotEmpty);
      final incident = candidate.incidents.first;
      expect(incident.kind, IncidentKind.accident);
      expect(incident.delay, const Duration(seconds: 480));
      // Placed on the route's own geometry, which is what lets the app say how
      // far ahead it is and compute a bypass around it.
      expect(incident.fromIndex, 10);
      expect(incident.toIndex, 20);
    });

    test('asks the provider for traffic in the first place', () async {
      final (tomtom, seen) = await _stubbed(_guidanceFixture);
      await tomtom.route(
        const RouteRequest(origin: _vieuxPort, destination: _nice),
      );
      // Without this the route carries no traffic sections and the warning
      // never has anything to announce.
      expect(seen.first.queryParametersAll['traffic'], contains('true'));
    });
  });

  group('against a real captured response', () {
    test('parses it and keeps both ends of the uncertainty band', () async {
      final (tomtom, _) = await _stubbed(_fixture);
      final result = await tomtom.route(RouteRequest(
        origin: _vieuxPort,
        destination: _cassis,
        departAt: DateTime(2026, 9, 15, 18),
      ));

      final route = (result as RoutesFound).candidates.single;
      expect(route.distanceMetres, 32256);
      expect(route.duration, const Duration(seconds: 2618));
      expect(route.durationNoTraffic, const Duration(seconds: 1881));
      expect(route.durationHistoricTraffic, const Duration(seconds: 2618));
      expect(route.geometry, hasLength(823));

      // 31.4 min free-flow against 43.6 min at 18:00 — a 12-minute band on a
      // 32 km trip, which is exactly the information a deadline needs.
      final band = route.uncertaintyBand!;
      expect(band.$1, const Duration(seconds: 1881));
      expect(band.$2, const Duration(seconds: 2618));
    });

    test('produces a risky verdict a single number could not', () async {
      final (tomtom, _) = await _stubbed(_fixture);
      final departure = DateTime(2026, 9, 15, 18);
      final result = await tomtom.route(RouteRequest(
        origin: _vieuxPort,
        destination: _cassis,
        departAt: departure,
      ));
      final route = (result as RoutesFound).candidates.single;

      // Free-flow arrives 18:31, typical traffic 18:43. Against an 18:40
      // deadline the two ends disagree, which is the whole point.
      final assessment = assessDeadline(
        candidate: route,
        departure: departure,
        deadline: DateTime(2026, 9, 15, 18, 40),
      );
      expect(assessment.verdict, DeadlineVerdict.risky);
      expect(assessment.feasible, isTrue);
    });

    test('sends arriveAt instead of departAt, never both', () async {
      final (tomtom, seen) = await _stubbed(_fixture);
      await tomtom.route(RouteRequest(
        origin: _vieuxPort,
        destination: _cassis,
        departAt: DateTime(2026, 9, 15, 13),
        arriveBy: DateTime(2026, 9, 15, 18),
      ));

      final query = seen.single.queryParameters;
      expect(query['arriveAt'], '2026-09-15T18:00:00');
      expect(query.containsKey('departAt'), isFalse);
      expect(query['computeTravelTimeFor'], 'all');
    });

    test('reports NO_ROUTE_FOUND as an answer, not a failure', () async {
      final (tomtom, _) = await _stubbed({
        'detailedError': {
          'code': 'NO_ROUTE_FOUND',
          'message': 'Engine could not find a valid route',
        }
      }, status: 400);

      final result = await tomtom
          .route(const RouteRequest(origin: _vieuxPort, destination: _cassis));
      expect(result, isA<NoRouteFound>());
    });
  });

  test('has no motorhome travel mode, and says so', () async {
    final result = await TomTomRouting(apiKey: 'x').route(const RouteRequest(
      origin: _vieuxPort,
      destination: _cassis,
      profile: VehicleProfile.motorhome,
    ));
    expect(result, isA<CapabilityMissing>());
  });

  group('live', () {
    final key = Platform.environment['TOMTOM_API_KEY'];
    final skip = key == null ? 'TOMTOM_API_KEY not set' : null;

    test('the departure hour changes the duration', () async {
      final tomtom = TomTomRouting(apiKey: key!);
      addTearDown(tomtom.close);

      Future<Duration> at(int hour) async {
        final result = await tomtom.route(RouteRequest(
          origin: _vieuxPort,
          destination: _nice,
          departAt: DateTime(2026, 9, 15, hour),
        ));
        return (result as RoutesFound).candidates.first.duration;
      }

      final night = await at(3);
      final evening = await at(18);

      // The assertion that justifies the whole adapter. Valhalla returns the
      // same number for both.
      expect(
        evening.inMinutes,
        greaterThan(night.inMinutes + 5),
        reason: 'historical traffic should make the evening slower',
      );
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

    test('arriveAt solves for a departure before the deadline', () async {
      final tomtom = TomTomRouting(apiKey: key!);
      addTearDown(tomtom.close);

      final deadline = DateTime(2026, 9, 15, 9);
      final result = await tomtom.route(RouteRequest(
        origin: _vieuxPort,
        destination: _nice,
        arriveBy: deadline,
      ));

      final route = (result as RoutesFound).candidates.first;
      // Arriving at 09:00 means driving through the morning peak, so the
      // allowance must exceed free-flow.
      expect(route.duration, greaterThan(route.durationNoTraffic!));
    }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));
  });
}
