import 'package:kartha_core/kartha_core.dart';
import 'package:test/test.dart';

final _t0 = DateTime(2026, 9, 15, 13, 0);

void main() {
  test('on route, nothing happens', () {
    final policy = ReroutePolicy();
    expect(
      policy.evaluate(isOffRoute: false, now: _t0),
      RerouteDecision.notNeeded,
    );
  });

  test('off route triggers exactly one attempt, not one per fix', () {
    // The failure this exists to prevent: a recalculation fired on every
    // position update, each superseded before it arrives.
    final policy = ReroutePolicy();
    var goes = 0;
    for (var i = 0; i < 10; i++) {
      final now = _t0.add(Duration(seconds: i));
      final decision = policy.evaluate(isOffRoute: true, now: now);
      if (decision == RerouteDecision.go) {
        goes++;
        policy.start(now);
        policy.finish();
      }
    }
    expect(goes, 1);
  });

  test('a second attempt is allowed once the cooldown has passed', () {
    final policy = ReroutePolicy(cooldown: const Duration(seconds: 20));
    expect(policy.evaluate(isOffRoute: true, now: _t0), RerouteDecision.go);
    policy.start(_t0);
    policy.finish();

    expect(
      policy.evaluate(
        isOffRoute: true,
        now: _t0.add(const Duration(seconds: 10)),
      ),
      RerouteDecision.waiting,
    );
    expect(
      policy.evaluate(
        isOffRoute: true,
        now: _t0.add(const Duration(seconds: 21)),
      ),
      RerouteDecision.go,
    );
  });

  test('nothing is attempted while one is in flight', () {
    final policy = ReroutePolicy();
    policy.evaluate(isOffRoute: true, now: _t0);
    policy.start(_t0);
    expect(
      policy.evaluate(
        isOffRoute: true,
        now: _t0.add(const Duration(minutes: 5)),
      ),
      RerouteDecision.waiting,
    );
    policy.finish();
  });

  test('it gives up rather than looping forever', () {
    // A driver ignoring the route, or a destination unreachable from here.
    // Recalculating is not the problem, so saying so once beats trying again.
    final policy = ReroutePolicy(maxAttempts: 3, cooldown: Duration.zero);
    for (var i = 0; i < 3; i++) {
      final now = _t0.add(Duration(seconds: i));
      expect(policy.evaluate(isOffRoute: true, now: now), RerouteDecision.go);
      policy.start(now);
      policy.finish();
    }
    expect(
      policy.evaluate(
        isOffRoute: true,
        now: _t0.add(const Duration(seconds: 10)),
      ),
      RerouteDecision.givenUp,
    );
    expect(policy.exhausted, isTrue);
  });

  test('time back on route forgives the earlier attempts', () {
    // Roadworks or a wrong lane should not count against trouble an hour later.
    final policy = ReroutePolicy(
      maxAttempts: 2,
      cooldown: Duration.zero,
      resetAfter: const Duration(minutes: 3),
    );
    for (var i = 0; i < 2; i++) {
      policy.evaluate(isOffRoute: true, now: _t0);
      policy.start(_t0);
      policy.finish();
    }
    expect(policy.exhausted, isTrue);

    policy.evaluate(
      isOffRoute: false,
      now: _t0.add(const Duration(minutes: 1)),
    );
    policy.evaluate(
      isOffRoute: false,
      now: _t0.add(const Duration(minutes: 5)),
    );
    expect(policy.attempts, 0);
    expect(
      policy.evaluate(
        isOffRoute: true,
        now: _t0.add(const Duration(minutes: 6)),
      ),
      RerouteDecision.go,
    );
  });

  group('a faster route appearing mid-drive', () {
    test('a small saving does not interrupt', () {
      // An app that switches on thirty seconds of arithmetic sends drivers
      // down side streets on noise.
      final policy = BetterRoutePolicy();
      expect(
        policy.worthOffering(
          current: const Duration(minutes: 40),
          candidate: const Duration(minutes: 37),
          now: _t0,
        ),
        isFalse,
      );
    });

    test('a large saving does', () {
      final policy = BetterRoutePolicy();
      expect(
        policy.worthOffering(
          current: const Duration(minutes: 40),
          candidate: const Duration(minutes: 28),
          now: _t0,
        ),
        isTrue,
      );
    });

    test('the saving must matter relative to what is left', () {
      // Five minutes off four hours is noise; off twenty it is not.
      final policy = BetterRoutePolicy();
      expect(
        policy.worthOffering(
          current: const Duration(hours: 4),
          candidate: const Duration(hours: 3, minutes: 54),
          now: _t0,
        ),
        isFalse,
      );
      expect(
        policy.worthOffering(
          current: const Duration(minutes: 20),
          candidate: const Duration(minutes: 13),
          now: _t0,
        ),
        isTrue,
      );
    });

    test('it does not ask twice in a row', () {
      final policy = BetterRoutePolicy();
      expect(
        policy.worthOffering(
          current: const Duration(minutes: 40),
          candidate: const Duration(minutes: 28),
          now: _t0,
        ),
        isTrue,
      );
      policy.offered(_t0);
      expect(
        policy.worthOffering(
          current: const Duration(minutes: 40),
          candidate: const Duration(minutes: 28),
          now: _t0.add(const Duration(minutes: 2)),
        ),
        isFalse,
      );
      expect(
        policy.worthOffering(
          current: const Duration(minutes: 40),
          candidate: const Duration(minutes: 28),
          now: _t0.add(const Duration(minutes: 11)),
        ),
        isTrue,
      );
    });
  });

  test('the spoken lines say what is happening', () {
    expect(RerouteAnnouncements.started, contains('Recalcul'));
    expect(
      RerouteAnnouncements.succeeded(const Duration(minutes: 23)),
      contains('23 minutes'),
    );
    expect(RerouteAnnouncements.givenUp, isNot(contains('Recalcul')));
  });
}
