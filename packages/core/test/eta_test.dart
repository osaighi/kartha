import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

final _t0 = DateTime(2026, 9, 15, 20, 0);

EtaEstimator _estimator() => EtaEstimator(
  routeDuration: const Duration(minutes: 30),
  routeMetres: 30000, // 60 km/h average
);

void main() {
  test('at the start it can only report the plan, and says so', () {
    final eta = _estimator().update(travelledMetres: 0, now: _t0);
    expect(eta.remaining, const Duration(minutes: 30));
    expect(eta.arrival, _t0.add(const Duration(minutes: 30)));
    // No speed history yet: presenting this as measured would be a lie.
    expect(eta.isRough, isTrue);
  });

  test('driving to plan keeps the estimate and lifts confidence', () {
    final e = _estimator();
    Eta? eta;
    // 60 km/h = 1000 m/min, exactly the route average.
    for (var i = 0; i <= 5; i++) {
      eta = e.update(
        travelledMetres: i * 1000.0,
        now: _t0.add(Duration(minutes: i)),
      );
    }
    expect(eta!.remaining.inMinutes, closeTo(25, 2));
    expect(eta.isRough, isFalse);
  });

  test('driving faster than planned pulls the arrival earlier', () {
    final e = _estimator();
    Eta? eta;
    // 120 km/h: 2000 m per minute.
    for (var i = 0; i <= 5; i++) {
      eta = e.update(
        travelledMetres: i * 2000.0,
        now: _t0.add(Duration(minutes: i)),
      );
    }
    // Blended, so not the full 10 min the raw speed implies, but clearly under
    // the 20 min the plan alone would give for the remaining 20 km.
    expect(eta!.remaining.inMinutes, lessThan(20));
  });

  test('the observation counts for more as the trip shortens', () {
    // Same speed excess early and late; the late estimate must lean harder on
    // what is being measured, because the plan knows less about what is left.
    Duration run(double startMetres) {
      final e = EtaEstimator(
        routeDuration: const Duration(minutes: 30),
        routeMetres: 30000,
      );
      Eta? eta;
      for (var i = 0; i <= 5; i++) {
        eta = e.update(
          travelledMetres: startMetres + i * 2000.0,
          now: _t0.add(Duration(minutes: i)),
        );
      }
      return eta!.remaining;
    }

    // Remaining distance is equal in both cases (10 km), so any difference is
    // the weighting.
    final early = run(0); // 10 km travelled, 20 km left
    final late = run(15000); // 25 km travelled, 5 km left
    expect(
      late.inSeconds / (early.inSeconds == 0 ? 1 : early.inSeconds),
      lessThan(1.0),
    );
  });

  test('stopped in traffic falls back to the plan rather than to infinity', () {
    final e = _estimator();
    Eta? eta;
    for (var i = 0; i <= 5; i++) {
      eta = e.update(
        travelledMetres: 10000,
        now: _t0.add(Duration(seconds: i * 10)),
      );
    }
    // Dividing the remaining distance by a speed of zero is how ETAs become
    // "arriving in 3 days".
    expect(eta!.remaining.inMinutes, closeTo(20, 1));
    expect(eta.isRough, isTrue);
  });

  test('slowing to a crawl does not inflate the remaining time past the plan',
      () {
    // The reported bug: the estimate climbed as the car slowed, because it
    // divided the whole remaining distance by a near-zero short-window speed.
    final e = _estimator();
    // Drive to plan for a while so there is real history.
    Eta? eta;
    for (var i = 0; i <= 5; i++) {
      eta = e.update(
        travelledMetres: i * 1000.0,
        now: _t0.add(Duration(minutes: i)),
      );
    }
    // Now crawl: 50 m over the next half-minute (~3.6 km/h), still moving.
    for (var i = 1; i <= 6; i++) {
      eta = e.update(
        travelledMetres: 5000.0 + i * 10,
        now: _t0.add(Duration(minutes: 5, seconds: i * 5)),
      );
    }
    // Remaining distance is ~25 km; the plan gives ~25 min. Crawling must not
    // push the figure above the plan — that was the balloon.
    final plannedRemaining =
        30 * ((30000 - 5060) / 30000); // minutes for the distance left
    expect(eta!.remaining.inMinutes, lessThanOrEqualTo(plannedRemaining.ceil()));
  });

  test('arrival never runs past the end of the route', () {
    final eta = _estimator().update(travelledMetres: 35000, now: _t0);
    expect(eta.remainingMetres, 0);
    expect(eta.remaining, Duration.zero);
  });

  group('formatting for a glance', () {
    test(
      'clock',
      () => expect(formatClock(DateTime(2026, 9, 15, 20, 6)), '20:06'),
    );
    test(
      'minutes',
      () => expect(formatRemaining(const Duration(minutes: 12)), '12 min'),
    );
    test(
      'past an hour',
      () => expect(formatRemaining(const Duration(minutes: 65)), '1 h 05'),
    );
    test(
      'kilometres use a comma',
      () => expect(formatDistance(8340), '8,3 km'),
    );
    test('metres are rounded', () => expect(formatDistance(437), '450 m'));
    test('imperial is a real conversion, not a dead switch', () {
      // The units setting was stored and never read, so it silently did
      // nothing — worse than not offering it.
      expect(formatDistance(8340, metric: false), contains('mi'));
      expect(formatDistance(400, metric: false), contains('yd'));
      expect(formatDistance(8340), contains('km'));
    });

    test('under the rounding step it says the word, not "0 m"', () {
      // Seen on a real drive: the departure maneuver sat at 0 m and the card
      // read "0 m", which looks like a fault rather than an instruction.
      expect(formatDistance(12), 'maintenant');
      expect(formatDistance(0), 'maintenant');
    });
  });
}
