import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

/// A straight-ish route heading east, ~50 points over ~5 km.
List<LatLng> _route() => [
  for (var i = 0; i < 50; i++) LatLng(43.30, 5.37 + i * 0.0012),
];

RouteCandidate _candidate({required int minutes, int? typicalMinutes}) =>
    RouteCandidate(
      distanceMetres: 5000,
      duration: Duration(minutes: minutes),
      durationHistoricTraffic: typicalMinutes == null
          ? null
          : Duration(minutes: typicalMinutes),
      geometry: _route(),
    );

const _detector = DisruptionDetector();

void main() {
  group('computing the bypass', () {
    const incident = RouteIncident(
      kind: IncidentKind.accident,
      fromIndex: 20,
      toIndex: 24,
      delay: Duration(minutes: 12),
    );
    final route = RouteCandidate(
      distanceMetres: 5000,
      duration: const Duration(minutes: 8),
      geometry: _route(),
    );

    test(
      'is refused outright by a provider that cannot exclude an area',
      () async {
        // Asking anyway would return the blocked road, presented as a way round.
        final bypass = await computeLocalBypass(
          route: route,
          incident: incident,
          port: _NoExclusionPort(),
          from: _route().first,
        );
        expect(bypass, isNull);
      },
    );
  });

  group('when to interrupt the driver', () {
    test('rush hour that is merely normal does not interrupt', () {
      // 40 min against a typical 38 for this road at this hour. Slow, but not
      // news. Interrupting here is how a warning system trains drivers to
      // ignore it.
      final c = _candidate(minutes: 40, typicalMinutes: 38);
      expect(_detector.excessOver(c), const Duration(minutes: 2));
      expect(_detector.shouldInterrupt(c, const []), isFalse);
    });

    test('worse than typical by more than the threshold interrupts', () {
      final c = _candidate(minutes: 55, typicalMinutes: 38);
      expect(_detector.shouldInterrupt(c, const []), isTrue);
    });

    test('a closure interrupts whatever the delay figure says', () {
      // The estimate for "the road is shut" is not to be trusted, so the
      // magnitude test is bypassed entirely.
      final c = _candidate(minutes: 39, typicalMinutes: 38);
      const closure = RouteIncident(
        kind: IncidentKind.closure,
        fromIndex: 30,
        toIndex: 33,
        delay: Duration.zero,
      );
      expect(_detector.shouldInterrupt(c, const [closure]), isTrue);
    });

    test(
      'without a historical baseline there is nothing to compare against',
      () {
        // A self-hosted Valhalla reports no typical time, so "unusual" is not a
        // question it can answer. Saying nothing is right; guessing is not.
        final c = _candidate(minutes: 55);
        expect(_detector.excessOver(c), isNull);
        expect(_detector.shouldInterrupt(c, const []), isFalse);
      },
    );
  });

  group('local bypass geometry', () {
    const incident = RouteIncident(
      kind: IncidentKind.accident,
      fromIndex: 20,
      toIndex: 24,
      delay: Duration(minutes: 12),
    );

    test('rejoins past the incident, not inside it', () {
      final geo = _route();
      final bypass = BypassGeometry.forIncident(incident, geo)!;
      expect(bypass.rejoinIndex, greaterThan(incident.toIndex));
      // ~400 m of margin at ~97 m between points.
      expect(bypass.rejoinIndex, lessThan(incident.toIndex + 10));
      expect(bypass.rejoin, geo[bypass.rejoinIndex]);
    });

    test('the exclusion ring is closed and small enough for Valhalla', () {
      final bypass = BypassGeometry.forIncident(incident, _route())!;
      expect(bypass.exclusion.first, bypass.exclusion.last);

      // Spike B: Valhalla rejects a ring over 10 km circumference, which is
      // what made real ZFE support impossible. A single incident is nowhere
      // near it — the constraint that blocked one feature is harmless here.
      var perimeter = 0.0;
      for (var i = 0; i < bypass.exclusion.length - 1; i++) {
        final a = bypass.exclusion[i], b = bypass.exclusion[i + 1];
        final dLat = (b.lat - a.lat) * 111132.0;
        final dLng = (b.lng - a.lng) * 81000.0;
        perimeter +=
            (dLat * dLat + dLng * dLng) / 1000; // rough, in metres²/1000
      }
      expect(bypass.exclusion, hasLength(5));
      expect(perimeter, lessThan(10000));
    });

    test('an incident at the very end of the route has no rejoin point', () {
      const atEnd = RouteIncident(
        kind: IncidentKind.accident,
        fromIndex: 47,
        toIndex: 49,
        delay: Duration(minutes: 12),
      );
      // Nothing left to rejoin: the honest answer is that a local bypass does
      // not exist, not a rejoin point beyond the destination.
      expect(BypassGeometry.forIncident(atEnd, _route()), isNull);
    });
  });
}

/// A port that declares no exclusion capability, to pin the refusal.
class _NoExclusionPort extends RoutingPort {
  @override
  String get name => 'no-exclusion';
  @override
  Set<RoutingCapability> get capabilities => const {};
  @override
  Future<RoutingResult> route(RouteRequest request) async => RoutesFound([
    RouteCandidate(
      distanceMetres: 9000,
      duration: const Duration(minutes: 9),
      geometry: const [LatLng(43.30, 5.37), LatLng(43.30, 5.42)],
    ),
  ]);
}
