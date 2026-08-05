/// Answering `arriveBefore` honestly.
///
/// A deadline is a hard constraint, so the answer must be feasible / not
/// feasible — never a route that quietly arrives late. But travel time is an
/// estimate, so a single number would be false precision. Where the provider
/// gives both a free-flow and a typical-traffic figure, those bound the spread
/// and the answer becomes a verdict with a reason attached.
library;

import 'routing_port.dart';

/// How a candidate fares against a deadline.
enum DeadlineVerdict {
  /// Arrives in time even at the pessimistic end.
  comfortable,

  /// Arrives in time on the typical estimate, but not at the pessimistic end.
  risky,

  /// Does not arrive in time even at the optimistic end.
  impossible,

  /// No deadline was asked for.
  notApplicable,
}

/// The verdict plus the numbers behind it, so the UI can explain itself and a
/// test can assert on something other than prose.
class DeadlineAssessment {
  const DeadlineAssessment({
    required this.verdict,
    required this.departure,
    required this.deadline,
    required this.optimisticArrival,
    required this.pessimisticArrival,
  });

  final DeadlineVerdict verdict;
  final DateTime departure;
  final DateTime deadline;
  final DateTime optimisticArrival;
  final DateTime pessimisticArrival;

  /// How much room is left against the deadline on the typical estimate.
  Duration get slack => deadline.difference(pessimisticArrival);

  bool get feasible => verdict != DeadlineVerdict.impossible;

  @override
  String toString() =>
      'DeadlineAssessment(${verdict.name}, '
      'optimistic=${optimisticArrival.toIso8601String()}, '
      'pessimistic=${pessimisticArrival.toIso8601String()})';
}

/// Assess [candidate] against [deadline], leaving at [departure].
///
/// When the provider offers no uncertainty band, the single duration is used
/// for both ends: the verdict is then only ever [DeadlineVerdict.comfortable]
/// or [DeadlineVerdict.impossible], which is the honest consequence of having
/// one number rather than an invented spread.
DeadlineAssessment assessDeadline({
  required RouteCandidate candidate,
  required DateTime departure,
  required DateTime deadline,
}) {
  final band = candidate.uncertaintyBand;
  final optimistic = band?.$1 ?? candidate.duration;
  final pessimistic = band?.$2 ?? candidate.duration;

  final optimisticArrival = departure.add(optimistic);
  final pessimisticArrival = departure.add(pessimistic);

  final verdict = switch (null) {
    _ when optimisticArrival.isAfter(deadline) => DeadlineVerdict.impossible,
    _ when pessimisticArrival.isAfter(deadline) => DeadlineVerdict.risky,
    _ => DeadlineVerdict.comfortable,
  };

  return DeadlineAssessment(
    verdict: verdict,
    departure: departure,
    deadline: deadline,
    optimisticArrival: optimisticArrival,
    pessimisticArrival: pessimisticArrival,
  );
}
