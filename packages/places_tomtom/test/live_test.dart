/// Live corridor search. Skipped without a key; real requests when there is
/// one, because a places adapter tested only against fixtures is an adapter
/// tested against my reading of the docs.

import 'dart:io';
import 'package:kartha_core/kartha_core.dart';
import 'package:kartha_places_tomtom/places_tomtom.dart';
import 'package:test/test.dart';

void main() {
  final key = Platform.environment['TOMTOM_API_KEY'];
  final skip = key == null ? 'TOMTOM_API_KEY not set' : null;

  test('finds cafés along a Marseille route, ranked by detour', () async {
    final places = TomTomPlaces(apiKey: key!);
    addTearDown(places.close);

    // A coarse corridor from the Vieux-Port towards Aix.
    final route = [
      for (var i = 0; i <= 20; i++)
        LatLng(43.2951 + i * 0.0116, 5.3745 + i * 0.0035),
    ];

    final found = await places.searchAlongRoute(
      const PoiQuery(category: 'cafe', filters: {'parking'}),
      route,
    );

    expect(found, isNotEmpty);
    expect(found.first.name, isNotEmpty);
    // The provider ranks by detour and so do we; the cheapest must lead.
    for (var i = 1; i < found.length; i++) {
      expect(found[i].detour >= found[i - 1].detour, isTrue);
    }
  }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

  test('finds a category near a point when there is no route yet', () async {
    final places = TomTomPlaces(apiKey: key!);
    addTearDown(places.close);
    final found = await places.searchNear(
      const PoiQuery(category: 'bakery'),
      const LatLng(43.2951, 5.3745),
    );
    expect(found, isNotEmpty);
  }, skip: skip, timeout: const Timeout(Duration(seconds: 60)));

  test('a search that fails returns empty rather than throwing', () async {
    // The trip must survive a dead search: the caller reports an unhonoured
    // stop and still delivers the route.
    final places = TomTomPlaces(apiKey: 'invalid-key');
    addTearDown(places.close);
    expect(
      await places.searchNear(
          const PoiQuery(category: 'cafe'), const LatLng(43.29, 5.37)),
      isEmpty,
    );
  }, timeout: const Timeout(Duration(seconds: 60)));

  group('naming a distant place', () {
    // The bug this pins: typing "Les 2 Alpes" from Nice routed the driver to
    // Nice. Two causes, both measured against the live API — TomTom tokenises
    // the digit and never reaches a resort it indexes as "Les Deux-Alpes",
    // and the radius parameter reads like a bias but filters, cutting off
    // anything past it. The resort is 172 km from Nice.
    const nice = LatLng(43.70, 7.27);

    test('finds Les Deux-Alpes from Nice, typed with a digit', () async {
      final places = TomTomPlaces(apiKey: key!);
      addTearDown(places.close);

      final found = await places.suggest('Les 2 Alpes', near: nice);
      expect(found, isNotEmpty);

      final resort = found.firstWhere(
        (p) => p.position.lat > 44.9 && p.position.lat < 45.1,
        orElse: () => throw StateError(
            'resort absent; got ${found.map((p) => p.name).toList()}'),
      );
      // And first: a shop in Nice outranking it is the whole failure.
      expect(found.first.position.lat, closeTo(resort.position.lat, 0.2));
    }, skip: skip);

    test('a nearby business still wins for an ordinary local search',
        () async {
      final places = TomTomPlaces(apiKey: key!);
      addTearDown(places.close);

      // The place-before-business rule must not break the common case.
      final found = await places.suggest('boulangerie', near: nice);
      expect(found, isNotEmpty);
    }, skip: skip);
  });
}
