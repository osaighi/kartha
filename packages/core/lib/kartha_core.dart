/// Kartha's domain core: intent, planning and scoring.
///
/// Pure Dart with no Flutter import and no I/O — everything external arrives
/// through ports. That constraint is what lets the phone UI, CarPlay, Android
/// Auto, the CLI and a future server share one planner instead of duplicating
/// it (ARCHITECTURE.md §2).
library;

export 'src/guidance/eta.dart';
export 'src/guidance/guidance.dart';
export 'src/guidance/reroute.dart';
export 'src/intent/intent_parser.dart';
export 'src/intent/trip_intent.dart';
export 'src/intent/validation.dart';
export 'src/intent/vocabulary.dart';
export 'src/monitoring/disruption.dart';
export 'src/monitoring/route_warning.dart';
export 'src/monitoring/trip_monitor.dart';
export 'src/ev/ev_planner.dart';
export 'src/places/places_port.dart';
export 'src/planning/composer.dart';
export 'src/planning/planner.dart';
export 'src/planning/scorers.dart';
export 'src/routing/deadline.dart';
export 'src/routing/routing_port.dart';
