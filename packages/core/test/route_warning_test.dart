import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

RouteCandidate _route({
  required int minutes,
  List<RouteIncident> incidents = const [],
  String label = 'r',
}) => RouteCandidate(
  distanceMetres: 26000,
  duration: Duration(minutes: minutes),
  geometry: const [
    LatLng(43.30, 5.37),
    LatLng(43.31, 5.40),
    LatLng(43.32, 5.45),
  ],
  incidents: incidents,
  label: label,
);

const _accident = RouteIncident(
  kind: IncidentKind.accident,
  fromIndex: 1,
  toIndex: 2,
  delay: Duration(minutes: 12),
  effectiveSpeedKmh: 8,
);

const _minorWorks = RouteIncident(
  kind: IncidentKind.roadWorks,
  fromIndex: 1,
  toIndex: 2,
  delay: Duration(seconds: 40),
  effectiveSpeedKmh: 90,
);

Plan _plan(List<RouteCandidate> candidates) => Plan(
  provider: 'tomtom',
  routes: [
    for (final c in candidates)
      ScoredRoute(candidate: c, total: 1.0, breakdown: const {}),
  ],
);

void main() {
  test('a clean route produces no warning', () {
    expect(warningFor(_plan([_route(minutes: 27)])), isNull);
  });

  test('an accident produces a warning naming the delay', () {
    final warning = warningFor(
      _plan([
        _route(minutes: 39, incidents: [_accident], label: 'main'),
        _route(minutes: 52, label: 'detour'),
      ]),
    )!;

    expect(warning.incidents, hasLength(1));
    expect(warning.totalDelay, const Duration(minutes: 12));
    expect(warning.hasBlocking, isTrue); // 8 km/h is a standstill
    expect(warning.worthSaying(), isTrue);

    final prompt = driverPrompt(warning);
    expect(prompt.spoken, contains('Accident'));
    expect(prompt.spoken, contains('bloquée'));
  });

  test('minor roadworks are not worth interrupting for', () {
    // Forty seconds is not news, and a GPS that says so teaches the driver to
    // stop listening.
    final warning = warningFor(
      _plan([
        _route(minutes: 28, incidents: [_minorWorks]),
      ]),
    )!;
    expect(warning.worthSaying(), isFalse);
  });

  test('carrying on is always offered, and offered first', () {
    final warning = warningFor(
      _plan([
        _route(minutes: 39, incidents: [_accident], label: 'main'),
        _route(minutes: 52, label: 'detour'),
      ]),
    )!;

    expect(warning.options.first, isA<KeepRoute>());
    expect(
      warning.options.first.estimatedArrivalDelta,
      const Duration(minutes: 12),
    );
  });

  test('the big detour is drawn from candidates already computed', () {
    final warning = warningFor(
      _plan([
        _route(minutes: 39, incidents: [_accident], label: 'main'),
        _route(minutes: 60, label: 'long'),
        _route(minutes: 52, label: 'shorter detour'),
      ]),
    )!;

    final detour = warning.options.whereType<FullDetour>().single;
    // The quickest clean alternative, not merely the first in the list.
    expect(detour.route.label, 'shorter detour');
    expect(detour.estimatedArrivalDelta, const Duration(minutes: 13));
  });

  group('the spoken prompt', () {
    RouteWarning w() => warningFor(
      _plan([
        _route(minutes: 39, incidents: [_accident], label: 'main'),
        _route(minutes: 52, label: 'detour'),
      ]),
    )!;

    test('is short enough to hear once, at speed', () {
      final prompt = driverPrompt(w());
      // Heard while driving, alongside two options. A long sentence is a
      // sentence the driver misses the end of.
      expect(prompt.announcement.split(' ').length, lessThanOrEqualTo(8));
      for (final choice in prompt.choices) {
        expect(choice.spoken.split(' ').length, lessThanOrEqualTo(3));
      }
      expect(prompt.spoken, endsWith('?'));
    });

    test('every choice has a button label as well as a spoken form', () {
      for (final choice in driverPrompt(w()).choices) {
        expect(choice.button, isNotEmpty);
        expect(choice.button.split(' ').length, lessThanOrEqualTo(2));
      }
    });

    test('the local bypass is only offered once it has been computed', () {
      expect(
        driverPrompt(w()).choices.map((c) => c.button),
        isNot(contains('Contourner')),
      );
      expect(
        driverPrompt(
          w(),
          localBypassAvailable: true,
        ).choices.map((c) => c.button),
        contains('Contourner'),
      );
    });

    test('recognises what a driver actually says, not the prompt verbatim', () {
      final prompt = driverPrompt(w(), localBypassAvailable: true);
      expect(prompt.interpret('vas-y continue')!.button, 'Continuer');
      expect(prompt.interpret('non on contourne plutôt')!.button, 'Contourner');
      expect(
        prompt.interpret('prends le grand détour')!.button,
        'Grand détour',
      );
      expect(prompt.interpret('tant pis')!.button, 'Continuer');
    });

    test('an unrecognised answer decides nothing', () {
      // The buttons are still on screen. Guessing would send someone down the
      // wrong road, which is worse than asking again.
      expect(driverPrompt(w()).interpret('euh... attends'), isNull);
    });
  });

  test('with no clean alternative, only carrying on is offered', () {
    // Honest: on a motorway there is often no way round, and a menu of
    // identical choices is worse than saying so.
    final warning = warningFor(
      _plan([
        _route(minutes: 39, incidents: [_accident], label: 'main'),
      ]),
    )!;
    expect(warning.options.whereType<FullDetour>(), isEmpty);
    expect(warning.options, hasLength(1));
  });
}
