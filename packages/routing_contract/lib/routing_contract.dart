/// The contract every [RoutingPort] must honour.
///
/// The vision's promise is that "chaque fournisseur peut être remplacé". That
/// is only true if it is tested, and tested the same way for each — otherwise
/// every adapter is correct against its author's assumptions and swapping one
/// for another surprises the planner. This is the shared suite: each adapter
/// runs it against itself.
///
/// Two tiers. The offline invariants hold with no network and run always —
/// naming, capability honesty, refusing rather than attempting what it cannot
/// do. The routed contract needs a real answer, so the adapter supplies one
/// from its own stub or a live server; the assertions on that answer are
/// shared here.
library;

import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

const _origin = LatLng(43.2951, 5.3745);
const _destination = LatLng(43.7000, 7.2700);

/// Invariants any port must hold without touching the network.
void runOfflineRoutingContract(String label, RoutingPort Function() make) {
  group('$label · contract (offline)', () {
    test('names itself', () {
      expect(make().name, isNotEmpty);
    });

    test('declares at least one capability', () {
      expect(make().capabilities, isNotEmpty);
    });

    test('refuses a request needing a capability it lacks', () async {
      final port = make();
      final request = _requestNeedingSomethingLacked(port);
      // A port that supports everything the contract knows how to ask for has
      // nothing to refuse; that is not a failure.
      if (request == null) return;
      final result = await port.route(request);
      expect(
        result,
        isA<CapabilityMissing>(),
        reason: 'a lacked capability must be reported, never quietly attempted',
      );
      expect((result as CapabilityMissing).missing, isNotEmpty);
    });

    test('checkCapabilities agrees with what route() would return', () {
      final port = make();
      final request = _requestNeedingSomethingLacked(port);
      if (request == null) return;
      expect(port.checkCapabilities(request), isA<CapabilityMissing>());
    });
  });
}

/// Invariants a *successful* route must hold.
///
/// [route] is provided by the adapter — wired to its own offline stub, or to a
/// live server behind [skip] — so this stays provider-agnostic while still
/// asserting the shape every planner downstream relies on.
void runRoutedContract(
  String label,
  Future<RoutingResult> Function() route, {
  String? skip,
}) {
  group('$label · contract (a route)', () {
    test('a routable request yields usable candidates', () async {
      final result = await route();
      expect(
        result,
        isA<RoutesFound>(),
        reason: 'a routable request must produce routes, not a failure',
      );
      final candidates = (result as RoutesFound).candidates;
      expect(candidates, isNotEmpty);
      for (final c in candidates) {
        // A line, not a point: guidance and the map both need geometry.
        expect(c.geometry.length, greaterThan(1), reason: 'geometry is a line');
        expect(
          c.duration,
          greaterThan(Duration.zero),
          reason: 'a route takes time',
        );
        expect(c.distanceMetres, greaterThan(0), reason: 'a route has length');
      }
    }, skip: skip);
  });
}

/// A request that requires a capability [port] does not declare, or null if it
/// declares everything the contract knows how to demand.
RouteRequest? _requestNeedingSomethingLacked(RoutingPort port) {
  final caps = port.capabilities;
  if (!caps.contains(RoutingCapability.timeDependent)) {
    return RouteRequest(
      origin: _origin,
      destination: _destination,
      departAt: DateTime(2030),
    );
  }
  if (!caps.contains(RoutingCapability.avoidPolygons)) {
    return const RouteRequest(
      origin: _origin,
      destination: _destination,
      excludeAreas: [
        [_origin, _destination, _origin],
      ],
    );
  }
  if (!caps.contains(RoutingCapability.tollControl)) {
    return const RouteRequest(
      origin: _origin,
      destination: _destination,
      avoidTolls: true,
    );
  }
  return null;
}
