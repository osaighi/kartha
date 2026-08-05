/// The Android Auto surface, seen from Dart.
///
/// The car screen is a view. Every decision — parsing, planning, scoring, the
/// disruption prompt — happens here, and the head unit is told what to draw.
/// That is what keeps the two screens showing the same trip instead of two
/// implementations that drift.
///
/// Until now this channel existed only on the Kotlin side: a handler waiting
/// for messages nobody sent. The car screen could never show anything but its
/// placeholder.
library;

import 'package:flutter/services.dart';
import 'package:kartha_core/kartha_core.dart' as k;

class CarLink {
  const CarLink._();

  static const _channel = MethodChannel('kartha/car');

  /// Every call is best-effort. There is no head unit most of the time, and a
  /// missing one must never interrupt the phone.
  static Future<void> _send(String method, [Map<String, Object?>? args]) async {
    try {
      await _channel.invokeMethod<void>(method, args);
    } catch (_) {}
  }

  /// What the car shows before a trip starts, and after one ends.
  static Future<void> trip({required String summary, String? detail}) =>
      _send('updateTrip', {'summary': summary, 'detail': detail});

  /// Flat [lat, lng, lat, lng, …]: a route is thousands of points and the
  /// channel copies every object it carries across.
  static Future<void> route(List<k.LatLng> geometry) => _send('updateRoute', {
    'points': [
      for (final p in geometry) ...[p.lat, p.lng],
    ],
  });

  static Future<void> position(k.LatLng where) =>
      _send('updatePosition', {'lat': where.lat, 'lng': where.lng});

  /// The live instruction, in the car's own vocabulary.
  ///
  /// Sent as fields rather than as a rendered string so the head unit can draw
  /// the manoeuvre in its own style at its own size — which is the point of a
  /// templated surface, and why the instruction looks like every other
  /// navigation app in that car instead of a phone screen on a dashboard.
  static Future<void> guidance({
    required k.ManeuverKind maneuver,
    required double distanceMetres,
    required String cue,
    String? road,
    k.ManeuverKind? nextManeuver,
    String? nextCue,
    required Duration remaining,
    required double remainingMetres,
    required DateTime arrival,
  }) => _send('updateGuidance', {
    'maneuver': maneuver.name,
    'distanceMetres': distanceMetres,
    'cue': cue,
    'road': road,
    'nextManeuver': nextManeuver?.name,
    'nextCue': nextCue,
    'remainingSeconds': remaining.inSeconds,
    'remainingMetres': remainingMetres,
    'arrivalEpochMillis': arrival.millisecondsSinceEpoch,
  });

  static Future<void> clear() => _send('clearGuidance');

  /// Put the incident question on the dashboard.
  ///
  /// Two choices at most: the head unit caps what it will draw, and a menu
  /// read at speed should be shorter than one read at a desk anyway. The
  /// phone keeps the full list.
  static Future<void> ask(String text, List<String> choices) =>
      _send('askDriver', {'text': text, 'choices': choices});

  static Future<void> clearQuestion() => _send('clearQuestion');

  /// Answers coming back from the car's buttons, as an index into the choices
  /// that were sent.
  static void onCarChoice(void Function(int index) handler) {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'carChoice') handler(call.arguments as int);
    });
  }
}
