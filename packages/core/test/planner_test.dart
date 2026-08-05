import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

const _origin = LatLng(43.2951, 5.3745);
const _destination = LatLng(43.2148, 5.5387);
final _now = DateTime(2026, 9, 15, 13, 0);

/// Straight line: two points, zero curvature.
List<LatLng> _straight() => const [_origin, _destination];

/// A wiggly line between the same endpoints, so curvature-based scorers have
/// something to see.
List<LatLng> _winding() {
  final pts = <LatLng>[_origin];
  for (var i = 1; i < 40; i++) {
    final t = i / 40;
    pts.add(
      LatLng(
        _origin.lat +
            (_destination.lat - _origin.lat) * t +
            (i.isEven ? 0.01 : -0.01),
        _origin.lng + (_destination.lng - _origin.lng) * t,
      ),
    );
  }
  return pts..add(_destination);
}

class _FakePort extends RoutingPort {
  _FakePort(this._byLabel, {Set<RoutingCapability>? caps})
    : capabilities =
          caps ??
          const {
            RoutingCapability.tollControl,
            RoutingCapability.highwayControl,
            RoutingCapability.alternates,
          };

  /// Candidates keyed by whether tolls/highways were avoided.
  final List<RouteCandidate> Function(RouteRequest) _byLabel;

  @override
  final Set<RoutingCapability> capabilities;

  @override
  String get name => 'fake';

  @override
  Future<RoutingResult> route(RouteRequest request) async =>
      checkCapabilities(request) ?? RoutesFound(_byLabel(request));
}

RouteCandidate _c({
  required double km,
  required int minutes,
  List<LatLng>? geometry,
  int? freeFlowMinutes,
  bool highway = false,
}) => RouteCandidate(
  distanceMetres: km * 1000,
  duration: Duration(minutes: minutes),
  durationNoTraffic: freeFlowMinutes == null
      ? null
      : Duration(minutes: freeFlowMinutes),
  geometry: geometry ?? _straight(),
  hasHighway: highway,
);

Planner _planner(RoutingPort port) => Planner(ports: [port], now: () => _now);

void main() {
  group('ranking', () {
    test('with no stated preference, the fastest wins', () async {
      final port = _FakePort(
        (r) => [
          if (!r.avoidTolls && !r.avoidHighways)
            _c(km: 26, minutes: 27, highway: true),
          if (r.avoidTolls) _c(km: 23, minutes: 24),
          if (r.avoidHighways) _c(km: 30, minutes: 41),
        ],
      );

      final plan = await _planner(port).plan(
        intent: const TripIntent(),
        origin: _origin,
        destination: _destination,
      );

      expect(plan.routes, isNotEmpty);
      expect(plan.best!.candidate.duration, const Duration(minutes: 24));
      // Spike B's Marseille oddity in miniature: the default is not fastest.
      expect(plan.best!.candidate.label, contains('sans péage'));
    });

    test(
      'a scenic preference prefers the winding road over the quick one',
      () async {
        final port = _FakePort(
          (r) => [
            if (!r.avoidTolls && !r.avoidHighways)
              _c(km: 26, minutes: 25, highway: true),
            if (r.avoidHighways) _c(km: 34, minutes: 48, geometry: _winding()),
          ],
        );

        final plan = await _planner(port).plan(
          intent: const TripIntent(soft: {SoftPreference.scenic: 1.0}),
          origin: _origin,
          destination: _destination,
        );

        expect(plan.best!.candidate.duration, const Duration(minutes: 48));
        expect(plan.best!.breakdown[SoftPreference.scenic], greaterThan(0.5));
      },
    );
  });

  group('preferences that cannot be honoured are reported', () {
    test('avoid_traffic without a free-flow time from the provider', () async {
      final port = _FakePort(
        (r) => [
          _c(km: 26, minutes: 27),
          if (r.avoidTolls) _c(km: 23, minutes: 24),
        ],
      );

      final plan = await _planner(port).plan(
        intent: const TripIntent(soft: {SoftPreference.avoidTraffic: 1.0}),
        origin: _origin,
        destination: _destination,
      );

      expect(plan.unhonoured, contains(SoftPreference.avoidTraffic));
      expect(
        plan.unhonoured[SoftPreference.avoidTraffic],
        contains('free-flow'),
      );
    });

    test(
      'avoid_traffic IS honoured when free-flow times are present',
      () async {
        final port = _FakePort(
          (r) => [
            _c(km: 26, minutes: 40, freeFlowMinutes: 25),
            if (r.avoidTolls) _c(km: 28, minutes: 30, freeFlowMinutes: 27),
          ],
        );

        final plan = await _planner(port).plan(
          intent: const TripIntent(soft: {SoftPreference.avoidTraffic: 1.0}),
          origin: _origin,
          destination: _destination,
        );

        expect(plan.unhonoured, isNot(contains(SoftPreference.avoidTraffic)));
        // 3 min of delay on 27 beats 15 on 25, despite being the longer road.
        expect(plan.best!.candidate.distanceMetres, 28000);
      },
    );

    test('night is not a route property and says so', () async {
      final port = _FakePort((r) => [_c(km: 26, minutes: 27)]);
      final plan = await _planner(port).plan(
        intent: const TripIntent(soft: {SoftPreference.night: 0.9}),
        origin: _origin,
        destination: _destination,
      );
      expect(plan.unhonoured[SoftPreference.night], contains('departure time'));
    });
  });

  group('deadlines', () {
    test('an infeasible route ranks below a feasible slower one', () async {
      // 13:00 now, deadline 14:00. The quick route has no free-flow figure so
      // it is judged on its single number; both are assessed the same way.
      final port = _FakePort(
        (r) => [
          _c(km: 26, minutes: 75, freeFlowMinutes: 70), // arrives 14:15
          if (r.avoidTolls) _c(km: 30, minutes: 50, freeFlowMinutes: 45),
        ],
        caps: const {
          RoutingCapability.tollControl,
          RoutingCapability.highwayControl,
          RoutingCapability.alternates,
          RoutingCapability.timeDependent,
          RoutingCapability.arriveBy,
        },
      );

      final plan = await _planner(port).plan(
        intent: const TripIntent(hard: [ArriveBefore('14:00')]),
        origin: _origin,
        destination: _destination,
      );

      expect(plan.feasible, isTrue);
      expect(plan.best!.deadline!.verdict, DeadlineVerdict.comfortable);
      expect(plan.routes.last.deadline!.verdict, DeadlineVerdict.impossible);
    });

    test(
      'a deadline against a provider without time dependence is refused',
      () async {
        final port = _FakePort((r) => [_c(km: 26, minutes: 27)]);
        final plan = await _planner(port).plan(
          intent: const TripIntent(hard: [ArriveBefore('14:00')]),
          origin: _origin,
          destination: _destination,
        );

        expect(plan.routes, isEmpty);
        expect(plan.problem, isA<CapabilityMissing>());
        expect(
          (plan.problem! as CapabilityMissing).missing,
          contains(RoutingCapability.timeDependent),
        );
        // arriveBy is not required: a deadline is asked as departAt = now.
        expect(
          (plan.problem! as CapabilityMissing).missing,
          isNot(contains(RoutingCapability.arriveBy)),
        );
      },
    );
  });

  test('near-identical candidates collapse to a single corridor', () async {
    // Digne → Barcelonnette in miniature: every option returns the same road.
    final port = _FakePort((r) => [_c(km: 84.5, minutes: 70)]);
    final plan = await _planner(port).plan(
      intent: const TripIntent(),
      origin: _origin,
      destination: _destination,
    );

    expect(plan.routes, hasLength(1));
    expect(plan.singleCorridor, isTrue);
  });

  test('re-labelling keeps maneuvers and incidents', () async {
    // Regression. The planner re-labels candidates to record which option set
    // produced them, and that copy dropped both fields. On a real phone it
    // showed as "pas d'instructions disponibles" and no guidance at all, while
    // every existing test passed because the fake ports produced neither.
    const maneuver = Maneuver(
      offsetMetres: 120,
      kind: ManeuverKind.turnLeft,
      point: _origin,
      message: 'Tournez à gauche',
    );
    const incident = RouteIncident(
      kind: IncidentKind.accident,
      fromIndex: 1,
      toIndex: 2,
      delay: Duration(minutes: 9),
    );

    final port = _FakePort(
      (r) => [
        RouteCandidate(
          distanceMetres: 26000,
          duration: const Duration(minutes: 27),
          geometry: _straight(),
          maneuvers: const [maneuver],
          incidents: const [incident],
        ),
      ],
    );

    final plan = await _planner(port).plan(
      intent: const TripIntent(),
      origin: _origin,
      destination: _destination,
    );

    expect(plan.best!.candidate.maneuvers, hasLength(1));
    expect(plan.best!.candidate.incidents, hasLength(1));
    // And the warning that depends on them can now fire.
    expect(warningFor(plan), isNotNull);
  });

  test('no provider at all is a reported problem, not an empty list', () async {
    final plan = await Planner(ports: const [], now: () => _now).plan(
      intent: const TripIntent(),
      origin: _origin,
      destination: _destination,
    );
    expect(plan.problem, isA<CapabilityMissing>());
    expect(plan.provider, 'none');
  });

  test('promoting an alternative keeps every other field', () {
    const plan = Plan(
      routes: [],
      provider: 'x',
      unhonoured: {SoftPreference.scenic: 'not supported'},
      singleCorridor: true,
    );
    // Empty is a no-op, and must not lose anything either.
    expect(plan.promoting(0).singleCorridor, isTrue);
    expect(plan.promoting(0).unhonoured, plan.unhonoured);
    expect(plan.promoting(0).provider, 'x');
  });
}
