import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

const _origin = LatLng(43.2951, 5.3745);
const _destination = LatLng(43.2148, 5.5387);
final _now = DateTime(2026, 9, 15, 13);

class _FakeRouting extends RoutingPort {
  _FakeRouting({this.duration = const Duration(minutes: 27)});
  final Duration duration;
  final List<RouteRequest> seen = [];

  @override
  String get name => 'fake';
  @override
  Set<RoutingCapability> get capabilities => const {
    RoutingCapability.tollControl,
    RoutingCapability.highwayControl,
    RoutingCapability.alternates,
  };

  @override
  Future<RoutingResult> route(RouteRequest request) async {
    seen.add(request);
    return RoutesFound([
      RouteCandidate(
        distanceMetres: 26000 + request.via.length * 1500,
        duration: duration + Duration(minutes: request.via.length * 4),
        geometry: const [_origin, LatLng(43.26, 5.45), _destination],
        maneuvers: const [
          Maneuver(offsetMetres: 0, kind: ManeuverKind.depart, point: _origin),
        ],
      ),
    ]);
  }
}

class _FakePlaces extends PlacesPort {
  _FakePlaces({this.alongResults, this.nearResults});
  final List<Poi>? alongResults;
  final List<Poi>? nearResults;
  PoiQuery? lastQuery;
  LatLng? lastCentre;
  bool searchedAlong = false;

  @override
  String get name => 'fake-places';

  @override
  Future<List<Poi>> searchAlongRoute(PoiQuery query, List<LatLng> route) async {
    lastQuery = query;
    searchedAlong = true;
    return alongResults ?? const [];
  }

  @override
  Future<List<Poi>> searchNear(PoiQuery query, LatLng centre) async {
    lastQuery = query;
    lastCentre = centre;
    return nearResults ?? const [];
  }
}

TripComposer _composer(RoutingPort routing, PlacesPort places) => TripComposer(
  planner: Planner(ports: [routing], now: () => _now),
  places: places,
  now: () => _now,
);

void main() {
  test('a trip with no stops routes once', () async {
    final routing = _FakeRouting();
    final trip = await _composer(routing, _FakePlaces()).compose(
      intent: const TripIntent(),
      origin: _origin,
      destination: _destination,
    );
    expect(trip.plan.best, isNotNull);
    expect(trip.stops, isEmpty);
    // Three variants of one pass — default, no-toll, no-motorway.
    expect(routing.seen.every((r) => r.via.isEmpty), isTrue);
  });

  test(
    'a café stop is chosen along the first route, then routed through',
    () async {
      // The wedge: « emmène-moi à Cassis en passant par un café avec parking ».
      final routing = _FakeRouting();
      final places = _FakePlaces(
        alongResults: [
          const Poi(
            name: 'Les Délices',
            position: LatLng(43.27, 5.44),
            detour: Duration(minutes: 4),
          ),
          const Poi(
            name: 'Café Maroco',
            position: LatLng(43.28, 5.42),
            detour: Duration(minutes: 1),
          ),
        ],
      );

      final trip = await _composer(routing, places).compose(
        intent: const TripIntent(
          destination: Place(kind: PlaceKind.named, value: 'Cassis'),
          stops: [
            Stop(kind: PlaceKind.category, value: 'cafe', filters: {'parking'}),
          ],
        ),
        origin: _origin,
        destination: _destination,
      );

      // The cheapest detour wins, not the first result.
      expect(trip.stops.single.chosen!.name, 'Café Maroco');
      expect(places.lastQuery!.category, 'cafe');
      expect(places.lastQuery!.filters, contains('parking'));
      // And the final route actually passes through it.
      expect(routing.seen.last.via, [const LatLng(43.28, 5.42)]);
      expect(trip.plan.best!.candidate.distanceMetres, greaterThan(26000));
    },
  );

  test(
    'a stop that cannot be found is reported, not silently dropped',
    () async {
      final trip = await _composer(_FakeRouting(), _FakePlaces()).compose(
        intent: const TripIntent(
          destination: Place(kind: PlaceKind.named, value: 'Cassis'),
          stops: [Stop(kind: PlaceKind.category, value: 'parcel_locker')],
        ),
        origin: _origin,
        destination: _destination,
      );

      expect(trip.plan.best, isNotNull, reason: 'the trip itself still works');
      expect(trip.unhonoured, hasLength(1));
      expect(trip.unhonoured.first.reason, contains('parcel_locker'));
    },
  );

  test('a category destination is resolved before routing', () async {
    // « Trouve-moi un café » — no destination coordinate exists yet.
    final places = _FakePlaces(
      nearResults: [
        const Poi(
          name: 'Café du Port',
          position: LatLng(43.30, 5.37),
          detour: Duration.zero,
        ),
      ],
    );
    final trip = await _composer(_FakeRouting(), places).compose(
      intent: const TripIntent(
        destination: Place(kind: PlaceKind.category, value: 'cafe'),
      ),
      origin: _origin,
    );

    expect(trip.destinationPoi!.name, 'Café du Port');
    expect(trip.plan.best, isNotNull);
  });

  group('a stop with a time', () {
    // A four-hour drive leaving at 08:00: noon is roughly halfway.
    // Four hours from Marseille to Les 2 Alpes: noon is roughly halfway.
    _FakeRouting longRoute() =>
        _FakeRouting(duration: const Duration(hours: 4));

    test('is searched where the driver will be then, not at the cheapest '
        'detour', () async {
      final places = _FakePlaces(
        nearResults: [
          const Poi(
            name: 'Auberge du Col',
            position: LatLng(44.8, 5.9),
            detour: Duration(minutes: 6),
          ),
        ],
      );

      final trip =
          await TripComposer(
            planner: Planner(ports: [longRoute()], now: () => _now),
            places: places,
            now: () => _now,
          ).compose(
            intent: TripIntent(
              destination: const Place(
                kind: PlaceKind.named,
                value: 'Les 2 Alpes',
              ),
              stops: const [
                Stop(
                  kind: PlaceKind.category,
                  value: 'restaurant',
                  at: '12:00',
                ),
              ],
              hard: [DepartAfter(DateTime(2026, 9, 15, 8).toIso8601String())],
            ),
            origin: _origin,
            destination: _destination,
          );

      // The corridor search must NOT have been used: a timed stop is a
      // position question, and searching the whole route would put lunch ten
      // minutes from home.
      expect(places.searchedAlong, isFalse);
      expect(places.lastCentre, isNotNull);
      expect(trip.stops.single.chosen!.name, 'Auberge du Col');
    });

    test('an hour outside the trip is reported, not silently placed', () async {
      // Lunch at noon on a 27-minute drive leaving at 08:00 has no answer.
      final places = _FakePlaces(
        nearResults: [
          const Poi(
            name: 'Quelque part',
            position: LatLng(44, 5),
            detour: Duration.zero,
          ),
        ],
      );

      final trip =
          await TripComposer(
            planner: Planner(ports: [_FakeRouting()], now: () => _now),
            places: places,
            now: () => _now,
          ).compose(
            intent: TripIntent(
              destination: const Place(kind: PlaceKind.named, value: 'Cassis'),
              stops: const [
                Stop(
                  kind: PlaceKind.category,
                  value: 'restaurant',
                  at: '12:00',
                ),
              ],
              hard: [DepartAfter(DateTime(2026, 9, 15, 8).toIso8601String())],
            ),
            origin: _origin,
            destination: _destination,
          );

      expect(trip.unhonoured, hasLength(1));
      expect(trip.unhonoured.first.reason, contains('en dehors du trajet'));
      expect(trip.plan.best, isNotNull, reason: 'the trip itself still works');
    });

    test('a place that is open beats a closer one that is shut', () async {
      // The decision a lunch stop actually turns on. No free provider gives
      // ratings, but opening hours are free — and an excellent restaurant
      // closed on a Monday is worth nothing.
      final noon = DateTime(2026, 9, 15, 12);
      final places = _FakePlaces(
        nearResults: [
          Poi(
            name: 'Le Fermé',
            position: const LatLng(44.8, 5.9),
            detour: const Duration(minutes: 2),
            openingHours: [
              OpeningRange(
                DateTime(2026, 9, 15, 18),
                DateTime(2026, 9, 15, 22),
              ),
            ],
          ),
          Poi(
            name: 'Auberge du Col',
            position: const LatLng(44.9, 5.95),
            detour: const Duration(minutes: 9),
            openingHours: [
              OpeningRange(
                DateTime(2026, 9, 15, 11, 30),
                DateTime(2026, 9, 15, 14),
              ),
            ],
          ),
        ],
      );

      final trip =
          await TripComposer(
            planner: Planner(
              ports: [_FakeRouting(duration: const Duration(hours: 4))],
              now: () => _now,
            ),
            places: places,
            now: () => _now,
          ).compose(
            intent: TripIntent(
              destination: const Place(
                kind: PlaceKind.named,
                value: 'Les 2 Alpes',
              ),
              stops: const [
                Stop(
                  kind: PlaceKind.category,
                  value: 'restaurant',
                  at: '12:00',
                ),
              ],
              hard: [DepartAfter(DateTime(2026, 9, 15, 8).toIso8601String())],
            ),
            origin: _origin,
            destination: _destination,
          );

      // Seven minutes further, but open.
      expect(trip.stops.single.chosen!.name, 'Auberge du Col');
      expect(places.nearResults!.first.openAt(noon), OpenAtTime.closed);
    });

    test('unknown hours rank above known-closed, not below', () async {
      // A provider with no hours for a village restaurant is common; dropping
      // those would leave nothing on half the routes in rural France.
      final places = _FakePlaces(
        nearResults: [
          Poi(
            name: 'Le Fermé',
            position: const LatLng(44.8, 5.9),
            detour: const Duration(minutes: 1),
            openingHours: [
              OpeningRange(
                DateTime(2026, 9, 15, 18),
                DateTime(2026, 9, 15, 22),
              ),
            ],
          ),
          const Poi(
            name: 'Chez Inconnu',
            position: LatLng(44.9, 5.95),
            detour: Duration(minutes: 12),
          ),
        ],
      );

      final trip =
          await TripComposer(
            planner: Planner(
              ports: [_FakeRouting(duration: const Duration(hours: 4))],
              now: () => _now,
            ),
            places: places,
            now: () => _now,
          ).compose(
            intent: TripIntent(
              destination: const Place(
                kind: PlaceKind.named,
                value: 'Les 2 Alpes',
              ),
              stops: const [
                Stop(
                  kind: PlaceKind.category,
                  value: 'restaurant',
                  at: '12:00',
                ),
              ],
              hard: [DepartAfter(DateTime(2026, 9, 15, 8).toIso8601String())],
            ),
            origin: _origin,
            destination: _destination,
          );
      expect(trip.stops.single.chosen!.name, 'Chez Inconnu');
    });

    test(
      'everything shut at that hour is reported, not chosen anyway',
      () async {
        final places = _FakePlaces(
          nearResults: [
            Poi(
              name: 'Le Fermé',
              position: const LatLng(44.8, 5.9),
              detour: const Duration(minutes: 1),
              openingHours: [
                OpeningRange(
                  DateTime(2026, 9, 15, 18),
                  DateTime(2026, 9, 15, 22),
                ),
              ],
            ),
          ],
        );

        final trip =
            await TripComposer(
              planner: Planner(
                ports: [_FakeRouting(duration: const Duration(hours: 4))],
                now: () => _now,
              ),
              places: places,
              now: () => _now,
            ).compose(
              intent: TripIntent(
                destination: const Place(
                  kind: PlaceKind.named,
                  value: 'Les 2 Alpes',
                ),
                stops: const [
                  Stop(
                    kind: PlaceKind.category,
                    value: 'restaurant',
                    at: '12:00',
                  ),
                ],
                hard: [DepartAfter(DateTime(2026, 9, 15, 8).toIso8601String())],
              ),
              origin: _origin,
              destination: _destination,
            );

        expect(trip.unhonoured, hasLength(1));
        expect(trip.unhonoured.first.reason, contains("rien d'ouvert"));
        expect(trip.plan.best, isNotNull);
      },
    );

    test('a stop with no time still uses the corridor search', () async {
      final places = _FakePlaces(
        alongResults: [
          const Poi(
            name: 'Café Maroco',
            position: LatLng(43.28, 5.42),
            detour: Duration(minutes: 1),
          ),
        ],
      );
      await _composer(_FakeRouting(), places).compose(
        intent: const TripIntent(
          destination: Place(kind: PlaceKind.named, value: 'Cassis'),
          stops: [Stop(kind: PlaceKind.category, value: 'cafe')],
        ),
        origin: _origin,
        destination: _destination,
      );
      expect(places.searchedAlong, isTrue);
    });
  });

  test('nothing nearby is an answer, not a crash', () async {
    final trip = await _composer(_FakeRouting(), _FakePlaces()).compose(
      intent: const TripIntent(
        destination: Place(kind: PlaceKind.category, value: 'cafe'),
      ),
      origin: _origin,
    );
    expect(trip.plan.best, isNull);
    expect(trip.plan.problem, isA<NoRouteFound>());
  });

  test(
    'routes through stops in road order, not the order they were said',
    () async {
      // The zigzag this prevents: ask for fuel and a coffee, have the composer
      // pick a station far along the corridor and a café near the start, and an
      // unordered via list sends the driver forward, back, and forward again.
      final routing = _FakeRouting();
      final places = _FakePlaces(
        alongResults: const [
          Poi(
            name: 'Station lointaine',
            position: LatLng(43.26, 5.45),
            detour: Duration(minutes: 2),
          ),
        ],
      );

      await TripComposer(
        planner: Planner(ports: [routing]),
        places: places,
      ).compose(
        intent: const TripIntent(
          destination: Place(kind: PlaceKind.named, value: 'Ailleurs'),
          stops: [
            Stop(kind: PlaceKind.category, value: 'fuel'),
            Stop(kind: PlaceKind.category, value: 'cafe'),
          ],
        ),
        origin: _origin,
        destination: _destination,
      );

      final withVias = routing.seen.where((r) => r.via.isNotEmpty).toList();
      expect(withVias, isNotEmpty, reason: 'the second pass must route via');
      final vias = withVias.last.via;

      // Whatever order they were requested in, each via must be no earlier along
      // the first-pass geometry than the one before it.
      const corridor = [_origin, LatLng(43.26, 5.45), _destination];
      int progress(LatLng p) {
        var best = 0;
        var score = double.infinity;
        for (var i = 0; i < corridor.length; i++) {
          final d =
              (corridor[i].lat - p.lat) * (corridor[i].lat - p.lat) +
              (corridor[i].lng - p.lng) * (corridor[i].lng - p.lng);
          if (d < score) {
            score = d;
            best = i;
          }
        }
        return best;
      }

      for (var i = 1; i < vias.length; i++) {
        expect(
          progress(vias[i]),
          greaterThanOrEqualTo(progress(vias[i - 1])),
          reason: 'via $i doubles back',
        );
      }
    },
  );
}
