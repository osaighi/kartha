/// When to recalculate, and when to stop trying.
///
/// The routing call is the easy part. The policy is what stops a GPS from
/// looping: a vehicle that is genuinely off route stays off route for several
/// fixes, so a naive "reroute whenever off route" fires again before the new
/// route has even been drawn, and again after that.
library;

/// Why a recalculation was or was not attempted, so the app can say something
/// truthful instead of going quiet.
enum RerouteDecision {
  /// On route, or not off route for long enough.
  notNeeded,

  /// Recalculate now.
  go,

  /// Off route, but a recalculation is already in flight or too recent.
  waiting,

  /// Repeated attempts have not helped. Stop trying and tell the driver.
  givenUp,
}

/// Decides whether to recalculate. Stateful: it remembers what it has already
/// tried, which is the whole point.
class ReroutePolicy {
  ReroutePolicy({
    this.cooldown = const Duration(seconds: 20),
    this.maxAttempts = 4,
    this.resetAfter = const Duration(minutes: 3),
  });

  /// Minimum gap between attempts.
  ///
  /// Long enough for a route to come back and be drawn. Without it, a driver
  /// deliberately taking a different road triggers a recalculation on every
  /// fix, each one superseded before it arrives.
  final Duration cooldown;

  /// How many times to try before concluding that recalculating is not the
  /// problem — a driver ignoring the route, or a destination that cannot be
  /// reached from where they now are.
  final int maxAttempts;

  /// Time back on route after which the attempt counter is forgiven.
  final Duration resetAfter;

  DateTime? _lastAttempt;
  DateTime? _backOnRouteSince;
  int _attempts = 0;
  bool _inFlight = false;

  int get attempts => _attempts;
  bool get exhausted => _attempts >= maxAttempts;

  /// Call on every position update.
  RerouteDecision evaluate({required bool isOffRoute, required DateTime now}) {
    if (!isOffRoute) {
      _backOnRouteSince ??= now;
      // A spell back on route means the earlier trouble was situational —
      // roadworks, a wrong lane — and should not count against the next one.
      if (now.difference(_backOnRouteSince!) >= resetAfter && _attempts > 0) {
        _attempts = 0;
      }
      return RerouteDecision.notNeeded;
    }

    _backOnRouteSince = null;
    if (_inFlight) return RerouteDecision.waiting;
    if (exhausted) return RerouteDecision.givenUp;

    final last = _lastAttempt;
    if (last != null && now.difference(last) < cooldown) {
      return RerouteDecision.waiting;
    }
    return RerouteDecision.go;
  }

  /// Mark a recalculation as started. Must be paired with [finish].
  void start(DateTime now) {
    _inFlight = true;
    _lastAttempt = now;
    _attempts++;
  }

  /// Mark it as finished, successfully or not.
  void finish() => _inFlight = false;

  /// A fresh route was accepted; treat the driver as back on track.
  void accepted(DateTime now) {
    _inFlight = false;
    _backOnRouteSince = now;
  }
}

/// What to say when recalculating.
///
/// Speaking immediately matters more than speaking well: the gap between
/// "you have left the route" and a new instruction is where a driver decides
/// the app has crashed.
class RerouteAnnouncements {
  const RerouteAnnouncements._();

  static const String started = 'Recalcul de l\'itinéraire.';

  static String succeeded(Duration duration) =>
      'Nouvel itinéraire, ${duration.inMinutes} minutes.';

  static const String failed =
      'Impossible de recalculer. Vérifiez la connexion.';

  /// Said once, not repeated: after this the driver is on their own and being
  /// told so every thirty seconds helps nobody.
  static const String givenUp =
      'Je n\'arrive pas à vous remettre sur un itinéraire. '
      'Reprenez la navigation quand vous voulez.';
}

/// Whether a freshly computed route is worth proposing mid-drive.
///
/// The other half of rerouting, and the one this project was missing: traffic
/// changes while you drive, and a navigation app that only reacts to you
/// leaving the route will happily hold you in a jam that formed ahead.
///
/// The danger is the opposite failure. An app that switches whenever the
/// arithmetic tips by thirty seconds sends the driver down side streets on
/// noise, so the bar is deliberately high and the driver is asked rather than
/// moved.
class BetterRoutePolicy {
  BetterRoutePolicy({
    this.minimumGain = const Duration(minutes: 5),
    this.minimumRelativeGain = 0.15,
    this.cooldown = const Duration(minutes: 10),
  });

  /// Absolute saving before it is worth interrupting.
  final Duration minimumGain;

  /// And a share of the remaining time, so five minutes off a four-hour drive
  /// does not interrupt while five minutes off twenty does.
  final double minimumRelativeGain;

  /// Never twice in quick succession, whatever the numbers say.
  final Duration cooldown;

  DateTime? _lastOffer;

  bool worthOffering({
    required Duration current,
    required Duration candidate,
    required DateTime now,
  }) {
    final last = _lastOffer;
    if (last != null && now.difference(last) < cooldown) return false;

    final gain = current - candidate;
    if (gain < minimumGain) return false;
    if (current.inSeconds <= 0) return false;
    if (gain.inSeconds / current.inSeconds < minimumRelativeGain) return false;

    return true;
  }

  void offered(DateTime now) => _lastOffer = now;
}

/// Said when a faster route appears. Short: it arrives unprompted.
String betterRouteOffer(Duration saved) =>
    'Un itinéraire plus rapide, ${saved.inMinutes} minutes de moins. On change ?';
