import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

/// A straight run of points ~5.5 km apart, so a known-length route can be
/// built without a real provider.
RouteCandidate _route(int steps) {
  final geometry = [
    for (var i = 0; i <= steps; i++) LatLng(43.0 + i * 0.05, 5.0),
  ];
  return RouteCandidate(
    distanceMetres: 0, // the planner measures the geometry itself
    duration: Duration(minutes: steps * 4),
    geometry: geometry,
  );
}

void main() {
  // ~150 km of range: 40 kWh usable, 18 kWh/100km → ~222 km full, ~150 at 68%.
  const car = EvProfile(
    usableKwh: 40,
    consumptionKwhPer100km: 18,
    socPercent: 80,
  );

  test('a trip within range needs no stop', () async {
    final plan = await const EvPlanner().plan(
      route: _route(6), // ~33 km
      profile: car,
      chargersNear: (_) async => const [],
    );
    expect(plan.feasible, isTrue);
    expect(plan.stops, isEmpty);
    expect(plan.arrivalSocPercent, greaterThan(car.arrivalReservePercent));
  });

  test('a trip beyond range charges along the way when a charger is there',
      () async {
    final plan = await const EvPlanner().plan(
      route: _route(60), // ~330 km, well past a full battery
      profile: car,
      // A charger wherever we look, sitting on the corridor.
      chargersNear: (near) async => [
        Poi(name: 'Ionity', position: near, detour: Duration.zero),
      ],
    );
    expect(plan.feasible, isTrue);
    expect(plan.stops, isNotEmpty);
    // Never planned to arrive below the reserve.
    expect(
      plan.arrivalSocPercent,
      greaterThanOrEqualTo(car.arrivalReservePercent - 0.01),
    );
    // Each stop charges to the target and takes real minutes.
    for (final s in plan.stops) {
      expect(s.departSocPercent, car.chargeTargetPercent);
      expect(s.chargeMinutes, greaterThan(0));
      expect(s.arrivalSocPercent, greaterThanOrEqualTo(0));
    }
  });

  test('beyond range with no charger is reported infeasible, not approximated',
      () async {
    final plan = await const EvPlanner().plan(
      route: _route(60),
      profile: car,
      chargersNear: (_) async => const [],
    );
    expect(plan.feasible, isFalse);
    expect(plan.problem, EvInfeasibility.noChargerInRange);
  });
}
