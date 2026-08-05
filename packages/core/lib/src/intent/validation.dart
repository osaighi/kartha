/// Validation of a parsed [TripIntent].
///
/// This is the validator `LlmPort` owns. Ollama Cloud does not support
/// structured outputs, so the schema is enforced here rather than by the
/// provider — and that turned out to be the right design regardless, since a
/// validator you own catches malformed output from *any* model, including ones
/// that claim schema support.
///
/// Messages are written to be fed back to the model on retry, so they say what
/// is wrong *and* what to do instead.
library;

import 'trip_intent.dart';
import 'vocabulary.dart';

/// A validation problem, in a form usable both as a retry prompt and as a log.
class IntentProblem {
  const IntentProblem(this.field, this.message);
  final String field;
  final String message;

  @override
  String toString() => '$field: $message';
}

/// Returns the problems with [intent]; empty means valid.
List<IntentProblem> validate(TripIntent intent) {
  final problems = <IntentProblem>[];

  if (intent.reject) {
    if (intent.destination != null || intent.stops.isNotEmpty) {
      problems.add(
        const IntentProblem(
          'reject',
          'a rejected utterance must not carry a destination or stops',
        ),
      );
    }
    // Everything else is meaningless once rejected.
    return problems;
  }

  if (intent.rejectReason != null) {
    problems.add(
      const IntentProblem('reject_reason', 'set only when reject is true'),
    );
  }

  _checkPlace(problems, 'origin', intent.origin);
  _checkPlace(problems, 'destination', intent.destination);
  for (var i = 0; i < intent.stops.length; i++) {
    _checkPlace(problems, 'stops[$i]', intent.stops[i]);
    _checkBefore(problems, 'stops[$i].before', intent.stops[i].before);
    _checkBefore(problems, 'stops[$i].at', intent.stops[i].at);
    if (intent.stops[i].at != null && intent.stops[i].before != null) {
      problems.add(
        IntentProblem(
          'stops[$i]',
          'set either `at` (around a time) or `before` (a deadline), not both',
        ),
      );
    }
  }

  for (final constraint in intent.hard) {
    switch (constraint) {
      case ArriveBefore(:final time):
        _checkClock(problems, 'arrive_before', time);
      case DepartAfter(:final time):
        final isInstant = DateTime.tryParse(time) != null;
        if (!_clock.hasMatch(time) && !_relative.hasMatch(time) && !isInstant) {
          problems.add(
            IntentProblem(
              'depart_after',
              '"$time" is none of HH:MM, a relative delay like "+20min", or a '
                  'full date-time like 2026-08-02T08:00',
            ),
          );
        }
      case BatteryPercent(:final percent):
        if (percent < 0 || percent > 100) {
          problems.add(
            IntentProblem('battery_pct', '$percent is outside 0..100'),
          );
        }
      case MaxRangeKm(:final km):
        if (km <= 0) {
          problems.add(IntentProblem('max_range_km', '$km must be positive'));
        }
      case AvoidZfe() ||
          AvoidTolls() ||
          AvoidHighways() ||
          AvoidFerries() ||
          VehicleProfileConstraint():
        break;
    }
  }

  final seen = <String>{};
  for (final constraint in intent.hard) {
    final type = constraint.toJson()['type'] as String;
    if (!seen.add(type) && type != 'avoid_zfe') {
      problems.add(IntentProblem(type, 'appears more than once'));
    }
  }

  for (final entry in intent.soft.entries) {
    if (entry.value < 0 || entry.value > 1) {
      problems.add(
        IntentProblem(
          'soft.${entry.key.wire}',
          '${entry.value} is outside 0..1',
        ),
      );
    }
  }

  return problems;
}

void _checkPlace(List<IntentProblem> problems, String field, Place? place) {
  if (place == null) return;

  switch (place.kind) {
    case PlaceKind.saved:
      if (!savedPlaces.contains(place.value)) {
        problems.add(
          IntentProblem(
            '$field.value',
            '"${place.value}" is not a saved place. kind="saved" is only for '
                '${savedPlaces.toList()..sort()}; use kind="category" otherwise, '
                'and let the resolver match it against the user\'s own places.',
          ),
        );
      }
    case PlaceKind.category:
      if (!poiCategories.contains(place.value)) {
        problems.add(
          IntentProblem(
            '$field.value',
            '"${place.value}" is not a known category. Use the English token '
                'from: ${(poiCategories.toList()..sort()).join(', ')}.',
          ),
        );
      }
    case PlaceKind.named:
      if (place.value == null || place.value!.trim().isEmpty) {
        problems.add(
          IntentProblem('$field.value', 'a named place needs a name'),
        );
      }
    case PlaceKind.unspecified || PlaceKind.current:
      if (place.value != null) {
        problems.add(
          IntentProblem(
            '$field.value',
            'kind="${place.kind.name}" takes no value',
          ),
        );
      }
  }

  for (final filter in place.filters) {
    if (!poiFilters.contains(filter)) {
      final proximity = _proximityWords.contains(filter.toLowerCase());
      problems.add(
        IntentProblem(
          '$field.filters',
          proximity
              ? '"$filter" is proximity, which is a weight, not a filter. '
                    'Use soft.short instead.'
              : '"$filter" is not a known filter. Valid: '
                    '${(poiFilters.toList()..sort()).join(', ')}.',
        ),
      );
    }
  }

  if (place.near != null && place.kind != PlaceKind.category) {
    problems.add(
      IntentProblem(
        '$field.near',
        'a spatial anchor only makes sense for a category search',
      ),
    );
  }
}

void _checkBefore(List<IntentProblem> problems, String field, String? value) {
  if (value == null) return;
  _checkClock(problems, field, value);
}

void _checkClock(List<IntentProblem> problems, String field, String value) {
  if (!_clock.hasMatch(value)) {
    problems.add(IntentProblem(field, '"$value" is not HH:MM on a 24h clock'));
  }
}

final _clock = RegExp(r'^([01]\d|2[0-3]):[0-5]\d$');
final _relative = RegExp(r'^\+\d+(min|h)$');

/// Filters that are really proximity, kept so the error message can say so.
const _proximityWords = {'nearby', 'nearest', 'near', 'proche', 'close'};
