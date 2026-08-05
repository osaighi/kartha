/// Charge-stop planning for an electric vehicle.
///
/// The first vertical that genuinely needs a loop: whether the car reaches the
/// destination depends on where it charges, and where it charges depends on how
/// far the charge before it carried — so the stops and the range determine each
/// other and must be solved together, not read off a table.
///
/// Deliberately honest about its edges. It plans stops *along the route it is
/// given* — it does not re-route the drive through each charger, which would
/// change the distances it is reasoning about; a charger is taken as near
/// enough to the corridor to count. And it uses whatever charge points the
/// [PlacesPort] returns, with no live availability: a station that exists on
/// the map may be occupied or broken in the world. Both limits are the honest
/// scope of a first slice, not oversights.
library;

import '../guidance/guidance.dart';
import '../places/places_port.dart';
import '../routing/routing_port.dart';

/// The energy state and appetite of one vehicle.
class EvProfile {
  const EvProfile({
    required this.usableKwh,
    required this.consumptionKwhPer100km,
    required this.socPercent,
    this.arrivalReservePercent = 10,
    this.chargeTargetPercent = 80,
    this.chargePowerKw = 50,
  });

  /// Usable battery capacity, kWh.
  final double usableKwh;

  /// Energy per 100 km. A single average on purpose: modelling speed, gradient
  /// and temperature is a later refinement, and a wrong-but-stated constant
  /// beats a precise-looking figure the inputs cannot support.
  final double consumptionKwhPer100km;

  /// Current charge, 0–100.
  final double socPercent;

  /// The charge the driver insists on still having on arrival — nobody wants
  /// to coast in on 1%.
  final double arrivalReservePercent;

  /// How full each stop charges to. Not 100: the last stretch to full is slow
  /// on a DC charger, so stopping at 80 and driving on is usually faster.
  final double chargeTargetPercent;

  /// Assumed charging power, kW. Flat here; a real curve tapers as the battery
  /// fills, which is the obvious next refinement.
  final double chargePowerKw;

  double get _kmPerPercent =>
      (usableKwh / 100) / consumptionKwhPer100km * 100;

  /// Range in kilometres at a given charge.
  double rangeKmAt(double soc) => _kmPerPercent * soc;

  /// Charge percent used to cover [km].
  double socForKm(double km) => km / _kmPerPercent;
}

/// One planned charge stop.
class EvChargeStop {
  const EvChargeStop({
    required this.charger,
    required this.distanceFromStartKm,
    required this.arrivalSocPercent,
    required this.departSocPercent,
    required this.chargeMinutes,
  });

  final Poi charger;
  final double distanceFromStartKm;
  final double arrivalSocPercent;
  final double departSocPercent;
  final int chargeMinutes;
}

/// Why a route could not be driven on charge.
enum EvInfeasibility {
  /// No charge point within reach of where the charge would run out.
  noChargerInRange,

  /// Even a full battery does not span the gap to the next charger — the stop
  /// exists but cannot be reached.
  gapTooLong,
}

/// The outcome: either a feasible drive with its stops, or why not.
class EvPlan {
  const EvPlan({
    required this.feasible,
    required this.stops,
    required this.arrivalSocPercent,
    this.problem,
  });

  final bool feasible;
  final List<EvChargeStop> stops;

  /// Charge on arrival if feasible; the charge at the point it got stuck if not.
  final double arrivalSocPercent;

  final EvInfeasibility? problem;
}

/// Plans charge stops for driving [route] on [profile].
///
/// [chargersNear] is injected — the planner never geocodes or calls a provider
/// itself, so it stays pure and testable. In the app it is a [PlacesPort]
/// corridor search for `ev_charger`; in tests it is a fake.
class EvPlanner {
  const EvPlanner({this.safetyPercent = 8, this.maxStops = 6});

  /// The charge never planned below this: a buffer for the model being wrong,
  /// and for the detour to the charger the route does not account for.
  final double safetyPercent;

  /// A cap so a pathological corridor cannot loop forever.
  final int maxStops;

  Future<EvPlan> plan({
    required RouteCandidate route,
    required EvProfile profile,
    required Future<List<Poi>> Function(LatLng near) chargersNear,
  }) async {
    final cumulative = GuidanceEngine.cumulativeDistances(route.geometry);
    final totalKm =
        (cumulative.isEmpty ? 0.0 : cumulative.last) / 1000.0;

    var soc = profile.socPercent;
    var atKm = 0.0;
    final stops = <EvChargeStop>[];
    final used = <String>{};

    while (true) {
      // Charge we would land on at the destination from here.
      final socAtDest = soc - profile.socForKm(totalKm - atKm);
      if (socAtDest >= profile.arrivalReservePercent) {
        return EvPlan(
          feasible: true,
          stops: stops,
          arrivalSocPercent: socAtDest,
        );
      }

      if (stops.length >= maxStops) {
        return EvPlan(
          feasible: false,
          stops: stops,
          arrivalSocPercent: soc,
          problem: EvInfeasibility.noChargerInRange,
        );
      }

      // Drive as far as the safety floor allows, then look for a charger there.
      final reachableKm = profile.rangeKmAt(soc - safetyPercent);
      final searchKm = atKm + reachableKm;
      if (searchKm <= atKm) {
        return EvPlan(
          feasible: false,
          stops: stops,
          arrivalSocPercent: soc,
          problem: EvInfeasibility.noChargerInRange,
        );
      }

      final point = _pointAtKm(route.geometry, cumulative, searchKm);
      final found = (await chargersNear(point))
          .where((c) => !used.contains(_key(c)))
          .toList();
      if (found.isEmpty) {
        return EvPlan(
          feasible: false,
          stops: stops,
          arrivalSocPercent: soc,
          problem: EvInfeasibility.noChargerInRange,
        );
      }

      // Nearest to the search point — the least detour off the corridor.
      found.sort(
        (a, b) => _metres(point, a.position).compareTo(_metres(point, b.position)),
      );
      final charger = found.first;
      used.add(_key(charger));

      // Where on the route this charger sits, and the charge left on arrival.
      final chargerKm = _nearestKm(route.geometry, cumulative, charger.position);
      final legKm = chargerKm - atKm;
      final arriveSoc = soc - profile.socForKm(legKm);
      if (arriveSoc < 0) {
        // The only charger found is beyond a full-safety leg — unreachable.
        return EvPlan(
          feasible: false,
          stops: stops,
          arrivalSocPercent: soc,
          problem: EvInfeasibility.gapTooLong,
        );
      }

      final target = profile.chargeTargetPercent;
      final addedKwh = (target - arriveSoc) / 100 * profile.usableKwh;
      final minutes = (addedKwh / profile.chargePowerKw * 60).round();
      stops.add(
        EvChargeStop(
          charger: charger,
          distanceFromStartKm: chargerKm,
          arrivalSocPercent: arriveSoc,
          departSocPercent: target,
          chargeMinutes: minutes,
        ),
      );
      soc = target;
      atKm = chargerKm;
    }
  }

  static String _key(Poi p) =>
      '${p.position.lat.toStringAsFixed(4)},${p.position.lng.toStringAsFixed(4)}';

  static LatLng _pointAtKm(
    List<LatLng> geometry,
    List<double> cumulative,
    double km,
  ) {
    final metres = km * 1000;
    for (var i = 0; i < cumulative.length; i++) {
      if (cumulative[i] >= metres) return geometry[i];
    }
    return geometry.isEmpty ? const LatLng(0, 0) : geometry.last;
  }

  static double _nearestKm(
    List<LatLng> geometry,
    List<double> cumulative,
    LatLng at,
  ) {
    var best = 0;
    var score = double.infinity;
    for (var i = 0; i < geometry.length; i++) {
      final d = _metres(geometry[i], at);
      if (d < score) {
        score = d;
        best = i;
      }
    }
    return cumulative[best] / 1000.0;
  }

  static double _metres(LatLng a, LatLng b) {
    const earth = 6371000.0;
    final dLat = (b.lat - a.lat) * 3.1415926535 / 180;
    final dLng = (b.lng - a.lng) * 3.1415926535 / 180;
    final lat1 = a.lat * 3.1415926535 / 180;
    final lat2 = b.lat * 3.1415926535 / 180;
    final h = _sin(dLat / 2) * _sin(dLat / 2) +
        _cos(lat1) * _cos(lat2) * _sin(dLng / 2) * _sin(dLng / 2);
    return 2 * earth * _asin(_sqrt(h < 1 ? h : 1));
  }

  static double _sin(double x) {
    var term = x, sum = x;
    for (var n = 1; n < 10; n++) {
      term *= -x * x / ((2 * n) * (2 * n + 1));
      sum += term;
    }
    return sum;
  }

  static double _cos(double x) {
    var term = 1.0, sum = 1.0;
    for (var n = 1; n < 10; n++) {
      term *= -x * x / ((2 * n - 1) * (2 * n));
      sum += term;
    }
    return sum;
  }

  static double _asin(double x) {
    // Good enough for a locate-nearest comparison; not a precision instrument.
    var term = x, sum = x;
    for (var n = 1; n < 12; n++) {
      term *= x * x * (2 * n - 1) * (2 * n - 1) / ((2 * n) * (2 * n + 1));
      sum += term;
    }
    return sum;
  }

  static double _sqrt(double x) {
    if (x <= 0) return 0;
    var g = x;
    for (var i = 0; i < 30; i++) {
      g = (g + x / g) / 2;
    }
    return g;
  }
}
