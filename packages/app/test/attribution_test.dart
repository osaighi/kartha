import 'package:flutter_test/flutter_test.dart';
import 'package:kartha_app/src/attribution.dart';

void main() {
  group('mapAttribution', () {
    test('OSM base map credits OpenStreetMap', () {
      final a = mapAttribution(tomtomBasemap: false);
      expect(a, contains('OpenStreetMap'));
      expect(a, isNot(contains('TomTom')));
    });

    test('TomTom base map credits both TomTom and OpenStreetMap', () {
      final a = mapAttribution(tomtomBasemap: true);
      expect(a, contains('TomTom'));
      expect(a, contains('OpenStreetMap'));
    });

    test('never invents a provider — only OSM and/or TomTom appear', () {
      for (final tomtom in [true, false]) {
        final a = mapAttribution(tomtomBasemap: tomtom);
        final credited = a
            .split('·')
            .map((s) => s.replaceAll('©', '').trim())
            .where((s) => s.isNotEmpty);
        for (final c in credited) {
          expect(
            c == 'TomTom' || c == 'OpenStreetMap contributors',
            isTrue,
            reason: 'unexpected credit: "$c"',
          );
        }
      }
    });
  });
}
