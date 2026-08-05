import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

/// ~2 km straight east from the Vieux-Port, one point every ~100 m.
List<LatLng> _route() => [
  for (var i = 0; i <= 20; i++) LatLng(43.2951, 5.3745 + i * 0.00123),
];

final _maneuvers = <Maneuver>[
  const Maneuver(
    offsetMetres: 0,
    kind: ManeuverKind.depart,
    point: LatLng(43.2951, 5.3745),
    message: 'Partir de Quai des Belges',
  ),
  const Maneuver(
    offsetMetres: 1000,
    kind: ManeuverKind.turnRight,
    point: LatLng(43.2951, 5.3868),
    message: 'Tournez à droite sur Rue Sainte',
  ),
  const Maneuver(
    offsetMetres: 2000,
    kind: ManeuverKind.arrive,
    point: LatLng(43.2951, 5.3991),
    message: 'Vous êtes arrivé',
  ),
];

GuidanceEngine _engine() =>
    GuidanceEngine(geometry: _route(), maneuvers: _maneuvers);

void main() {
  group('position along the route', () {
    test('snaps a nearby position and measures progress', () {
      final state = _engine().update(const LatLng(43.29515, 5.3806));
      expect(state.isOffRoute, isFalse);
      expect(state.offRouteMetres, lessThan(20));
      expect(state.travelledMetres, closeTo(495, 60));
    });

    test('reports the next maneuver, not the one just passed', () {
      final engine = _engine();
      final state = engine.update(const LatLng(43.2951, 5.3900));
      expect(state.nextManeuver!.kind, ManeuverKind.arrive);
    });
  });

  group('what the driver needs to place themselves', () {
    test('the maneuver after next is exposed', () {
      // Two turns close together: showing only the first is how a driver takes
      // the right one and misses the second.
      final state = _engine().update(const LatLng(43.2951, 5.3800));
      expect(state.nextManeuver!.kind, ManeuverKind.turnRight);
      expect(state.followingManeuver!.kind, ManeuverKind.arrive);
    });

    test('the current street is the last one passed, not the next one', () {
      final engine = _engine();
      // Past the departure, before the turn: we are on Quai des Belges.
      final state = engine.update(const LatLng(43.2951, 5.3800));
      expect(
        state.currentStreet,
        isNull,
        reason: 'the fixture departure carries no street',
      );

      final withStreets = GuidanceEngine(
        geometry: _route(),
        maneuvers: const [
          Maneuver(
            offsetMetres: 0,
            kind: ManeuverKind.depart,
            point: LatLng(43.2951, 5.3745),
            street: 'Quai des Belges',
          ),
          Maneuver(
            offsetMetres: 1000,
            kind: ManeuverKind.turnRight,
            point: LatLng(43.2951, 5.3868),
            street: 'Rue Sainte',
          ),
        ],
      );
      final s2 = withStreets.update(const LatLng(43.2951, 5.3800));
      expect(s2.currentStreet, 'Quai des Belges');
      expect(s2.nextManeuver!.street, 'Rue Sainte');
    });
  });

  group('off-route', () {
    test('a single bad fix does not trigger it', () {
      // One stray fix under a bridge must not cause a reroute.
      final engine = _engine();
      final state = engine.update(const LatLng(43.2990, 5.3806));
      expect(state.offRouteMetres, greaterThan(45));
      expect(state.isOffRoute, isFalse);
    });

    test('three consecutive ones do', () {
      final engine = _engine();
      GuidanceState? state;
      for (var i = 0; i < 3; i++) {
        state = engine.update(LatLng(43.2990, 5.3806 + i * 0.0001));
      }
      expect(state!.isOffRoute, isTrue);
    });
  });

  group('announcements', () {
    test('departure is announced, then silence until the turn is near', () {
      final engine = _engine();
      // At the start, "depart" is due and correctly spoken.
      final start = engine.update(const LatLng(43.2951, 5.3745));
      expect(engine.announcementFor(start)!.maneuver.kind, ManeuverKind.depart);

      // 300 m along, the turn is still 700 m off — outside the early threshold
      // at 50 km/h, so nothing more is said.
      final later = engine.update(const LatLng(43.2951, 5.3782));
      expect(engine.announcementFor(later), isNull);
    });

    test('each stage fires once, and only once', () {
      final engine = _engine();
      final said = <String>[];
      // Walk the route in ~100 m steps.
      for (var i = 0; i <= 12; i++) {
        final state = engine.update(LatLng(43.2951, 5.3745 + i * 0.00123));
        final a = engine.announcementFor(state);
        if (a != null) said.add('${a.stage.name}:${a.distanceMetres.round()}');
      }
      // Departure aside, no stage of the turn may be announced twice.
      final stages = said.map((s) => s.split(':').first).toList();
      expect(
        stages.length - stages.toSet().length,
        lessThanOrEqualTo(1),
        reason: 'a stage was announced twice: $said',
      );
      expect(stages, contains('prepare'));
      expect(stages, contains('immediate'));
    });

    test('thresholds scale with speed', () {
      // At 130 km/h, 300 m is under nine seconds — too late to change lane, so
      // the same distance must count as "immediate" rather than "prepare".
      final fast = _engine();
      final slow = _engine();
      // ~250 m before the turn at 1000 m.
      const position = LatLng(43.2951, 5.3838);
      // Consume the departure announcement first on both.
      fast.announcementFor(fast.update(const LatLng(43.2951, 5.3745)));
      slow.announcementFor(slow.update(const LatLng(43.2951, 5.3745)));

      final a = fast.announcementFor(
        fast.update(position),
        speedMetresPerSecond: 36,
      );
      final b = slow.announcementFor(
        slow.update(position),
        speedMetresPerSecond: 8,
      );
      // At 130 km/h the same distance is urgent; at 29 km/h it is preparation.
      expect(a!.stage.index, greaterThan(b!.stage.index));
    });

    test('uses the provider wording rather than composing French', () {
      // "sur le Rue Sainte" is what a template produces; the provider knows.
      final text = GuidanceEngine.phrase(
        _maneuvers[1],
        AnnouncementStage.prepare,
        200,
      );
      expect(text, contains('Tournez à droite sur Rue Sainte'));
      expect(text, contains('200 mètres'));
    });

    test('spoken distances are rounded, not exact', () {
      expect(
        GuidanceEngine.phrase(_maneuvers[1], AnnouncementStage.early, 347),
        contains('350 mètres'),
      );
      expect(
        GuidanceEngine.phrase(_maneuvers[1], AnnouncementStage.early, 640),
        contains('600 mètres'),
      );
      expect(
        GuidanceEngine.phrase(_maneuvers[1], AnnouncementStage.early, 1420),
        contains('1,4 kilomètres'),
      );
    });

    test('arrival is phrased as arrival, not as a turn', () {
      final text = GuidanceEngine.phrase(
        _maneuvers[2],
        AnnouncementStage.immediate,
        10,
      );
      expect(text, 'Vous êtes arrivé.');
    });

    test('nothing is announced while off route', () {
      final engine = _engine();
      GuidanceState? state;
      for (var i = 0; i < 3; i++) {
        state = engine.update(LatLng(43.2990, 5.3806 + i * 0.0001));
      }
      expect(engine.announcementFor(state!), isNull);
    });
  });
}
