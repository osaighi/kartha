import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

/// An adapter that declares nothing, to exercise the guard.
class _Barebones extends RoutingPort {
  @override
  String get name => 'barebones';
  @override
  Set<RoutingCapability> get capabilities => const {};
  @override
  Future<RoutingResult> route(RouteRequest request) async =>
      checkCapabilities(request) ?? const RoutesFound([]);
}

const _origin = LatLng(43.2951, 5.3745);
const _destination = LatLng(43.2148, 5.5387);

RouteCandidate _candidate({
  required Duration duration,
  Duration? noTraffic,
  Duration? historic,
}) => RouteCandidate(
  distanceMetres: 26390,
  duration: duration,
  durationNoTraffic: noTraffic,
  durationHistoricTraffic: historic,
  geometry: const [_origin, _destination],
);

void main() {
  group('capability guard', () {
    test(
      'a deadline against an adapter without arriveBy is reported',
      () async {
        final result = await _Barebones().route(
          RouteRequest(
            origin: _origin,
            destination: _destination,
            arriveBy: DateTime(2026, 9, 15, 18),
          ),
        );

        expect(result, isA<CapabilityMissing>());
        expect(
          (result as CapabilityMissing).missing,
          containsAll({
            RoutingCapability.arriveBy,
            RoutingCapability.timeDependent,
          }),
        );
      },
    );

    test('a plain request passes through', () async {
      final result = await _Barebones().route(
        const RouteRequest(origin: _origin, destination: _destination),
      );
      expect(result, isA<RoutesFound>());
    });

    test(
      'required capabilities are derived from the request, not declared',
      () {
        final request = RouteRequest(
          origin: _origin,
          destination: _destination,
          avoidTolls: true,
          alternates: 2,
          departAt: DateTime(2026, 9, 15, 8),
        );
        expect(request.required, {
          RoutingCapability.tollControl,
          RoutingCapability.alternates,
          RoutingCapability.timeDependent,
        });
      },
    );
  });

  group('uncertainty band', () {
    test('is null when the provider gave a single number', () {
      expect(
        _candidate(duration: const Duration(minutes: 40)).uncertaintyBand,
        isNull,
      );
    });

    test('brackets free-flow and typical traffic', () {
      final band = _candidate(
        duration: const Duration(minutes: 52),
        noTraffic: const Duration(minutes: 40),
        historic: const Duration(minutes: 65),
      ).uncertaintyBand;

      expect(band!.$1, const Duration(minutes: 40));
      expect(band.$2, const Duration(minutes: 65));
    });

    test('orders the ends even if the provider does not', () {
      final band = _candidate(
        duration: const Duration(minutes: 52),
        noTraffic: const Duration(minutes: 70),
        historic: const Duration(minutes: 45),
      ).uncertaintyBand;
      expect(band!.$1, const Duration(minutes: 45));
      expect(band.$2, const Duration(minutes: 70));
    });
  });

  group('deadline assessment', () {
    final departure = DateTime(2026, 9, 15, 13, 0);
    final deadline = DateTime(2026, 9, 15, 14, 0);

    DeadlineAssessment assess(RouteCandidate c) =>
        assessDeadline(candidate: c, departure: departure, deadline: deadline);

    test('comfortable when even the pessimistic end arrives in time', () {
      final a = assess(
        _candidate(
          duration: const Duration(minutes: 40),
          noTraffic: const Duration(minutes: 35),
          historic: const Duration(minutes: 45),
        ),
      );
      expect(a.verdict, DeadlineVerdict.comfortable);
      expect(a.feasible, isTrue);
      expect(a.slack, const Duration(minutes: 15));
    });

    test('risky when only the optimistic end arrives in time', () {
      final a = assess(
        _candidate(
          duration: const Duration(minutes: 52),
          noTraffic: const Duration(minutes: 40),
          historic: const Duration(minutes: 75),
        ),
      );
      expect(a.verdict, DeadlineVerdict.risky);
      expect(a.feasible, isTrue);
      expect(a.slack.isNegative, isTrue);
    });

    test('impossible when even free-flow arrives late', () {
      final a = assess(
        _candidate(
          duration: const Duration(minutes: 90),
          noTraffic: const Duration(minutes: 80),
          historic: const Duration(minutes: 110),
        ),
      );
      expect(a.verdict, DeadlineVerdict.impossible);
      expect(a.feasible, isFalse);
    });

    test('with one number there is no risky verdict, only in or out', () {
      // The honest consequence of a provider that offers no band: we must not
      // invent a spread in order to look nuanced.
      expect(
        assess(_candidate(duration: const Duration(minutes: 45))).verdict,
        DeadlineVerdict.comfortable,
      );
      expect(
        assess(_candidate(duration: const Duration(minutes: 75))).verdict,
        DeadlineVerdict.impossible,
      );
    });
  });
}
