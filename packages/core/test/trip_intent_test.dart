/// The 51 golden intents from Spike C are this package's regression suite.
///
/// Every expectation in the corpus must parse into a `TripIntent`, validate,
/// and survive a JSON round trip. If the Dart type and the parser's schema ever
/// drift apart, this is where it shows.

import 'dart:convert';
import 'dart:io';

import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

const _corpusPath = '../../spikes/spike-c-intent/corpus.json';

List<Map<String, dynamic>> _loadCorpus() {
  final file = File(_corpusPath);
  if (!file.existsSync()) {
    throw StateError(
      'corpus not found at $_corpusPath — run from packages/core',
    );
  }
  return (jsonDecode(file.readAsStringSync()) as List)
      .cast<Map<String, dynamic>>();
}

void main() {
  group('golden corpus', () {
    final corpus = _loadCorpus();

    test('is not empty', () => expect(corpus, isNotEmpty));

    for (final entry in corpus) {
      final id = entry['id'] as String;
      final expected = (entry['expect'] as Map).cast<String, dynamic>();

      test('$id parses and validates', () {
        final intent = TripIntent.fromJson(expected);
        final problems = validate(intent);
        expect(
          problems,
          isEmpty,
          reason:
              '« ${entry['utterance']} »\n'
              '${problems.map((p) => '  - $p').join('\n')}',
        );
      });

      test('$id survives a JSON round trip', () {
        final once = TripIntent.fromJson(expected);
        final twice = TripIntent.fromJson(once.toJson());
        expect(twice.reject, once.reject);
        expect(twice.destination, once.destination);
        expect(twice.origin, once.origin);
        expect(twice.stops.length, once.stops.length);
        expect(twice.hard.length, once.hard.length);
        expect(twice.soft, once.soft);
      });
    }
  });

  group('validation rejects what v1 closed', () {
    test('an unknown category, naming the valid ones', () {
      final problems = validate(
        const TripIntent(
          destination: Place(kind: PlaceKind.category, value: 'gas_station'),
        ),
      );
      expect(problems, hasLength(1));
      expect(problems.single.message, contains('fuel'));
    });

    test('a saved place that is not home or work', () {
      final problems = validate(
        const TripIntent(
          destination: Place(kind: PlaceKind.saved, value: 'school'),
        ),
      );
      expect(problems.single.message, contains('kind="category"'));
    });

    test('proximity smuggled in as a filter, pointing at soft.short', () {
      final problems = validate(
        const TripIntent(
          destination: Place(
            kind: PlaceKind.category,
            value: 'restaurant',
            filters: {'nearest'},
          ),
        ),
      );
      expect(problems.single.message, contains('soft.short'));
    });

    test('a soft weight outside 0..1', () {
      final problems = validate(
        const TripIntent(soft: {SoftPreference.scenic: 1.5}),
      );
      expect(problems.single.field, 'soft.scenic');
    });

    test('a malformed clock time', () {
      final problems = validate(const TripIntent(hard: [ArriveBefore('18h')]));
      expect(problems.single.message, contains('24h'));
    });

    test('a rejection carrying a destination', () {
      final problems = validate(
        const TripIntent(
          reject: true,
          rejectReason: RejectReason.notNavigation,
          destination: Place(kind: PlaceKind.named, value: 'Nice'),
        ),
      );
      expect(problems, hasLength(1));
    });

    test('a duplicated hard constraint', () {
      final problems = validate(
        const TripIntent(hard: [AvoidTolls(), AvoidTolls()]),
      );
      expect(problems.single.message, contains('more than once'));
    });
  });

  group('validation accepts what v1 opened', () {
    test('avoid_zfe keeps its zone name', () {
      const intent = TripIntent(hard: [AvoidZfe('Marseille')]);
      expect(validate(intent), isEmpty);
      expect(intent.toJson()['hard'], [
        {'type': 'avoid_zfe', 'value': 'Marseille'},
      ]);
    });

    test('a relative departure delay', () {
      expect(
        validate(const TripIntent(hard: [DepartAfter('+20min')])),
        isEmpty,
      );
    });

    test('a spatial anchor on a category search', () {
      expect(
        validate(
          const TripIntent(
            destination: Place(
              kind: PlaceKind.category,
              value: 'parking',
              near: 'Vieux-Port',
              filters: {'cheap'},
            ),
          ),
        ),
        isEmpty,
      );
    });

    test('the three destination states are distinguishable', () {
      const noJourney = TripIntent(soft: {SoftPreference.night: 0.9});
      const openEnded = TripIntent(
        destination: Place(kind: PlaceKind.unspecified),
      );
      const named = TripIntent(
        destination: Place(kind: PlaceKind.named, value: 'Nice'),
      );

      expect(noJourney.requestsJourney, isFalse);
      expect(openEnded.requestsJourney, isTrue);
      expect(openEnded.destination!.isUnspecified, isTrue);
      expect(named.requestsJourney, isTrue);
      expect(named.destination!.isUnspecified, isFalse);
    });
  });

  group('vehicle profiles', () {
    test('camping-car is not a profile; motorhome is', () {
      expect(VehicleProfile.tryParse('camping-car'), isNull);
      expect(VehicleProfile.tryParse('motorhome'), VehicleProfile.motorhome);
    });
  });
}
