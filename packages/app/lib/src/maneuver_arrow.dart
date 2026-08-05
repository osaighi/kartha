/// Manoeuvre arrows drawn rather than borrowed.
///
/// Material's turn glyphs are hairline shapes sized for a settings list. On a
/// card read in peripheral vision at 90 km/h the difference between a slight
/// right and a sharp right has to survive a glance, and weight is what carries
/// it. There is no icon font here worth pulling in for thirteen shapes, so
/// they are drawn.
///
/// Every path lives in a 100x100 box and is scaled to the widget. The
/// coordinates were laid out and rendered offline before being brought here,
/// because geometry typed blind reads as a scribble and the only way to know
/// is to look at it.
library;

import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:kartha_core/kartha_core.dart' as k;

class ManeuverArrow extends StatelessWidget {
  const ManeuverArrow({
    super.key,
    required this.kind,
    this.size = 40,
    this.color = Colors.white,
  });

  final k.ManeuverKind? kind;
  final double size;
  final Color color;

  @override
  Widget build(BuildContext context) => SizedBox(
    width: size,
    height: size,
    child: CustomPaint(painter: _ArrowPainter(kind, color)),
  );
}

/// One arrowhead: where it points, and which way it is travelling.
class _Head {
  const _Head(this.tip, this.angle, [this.size = 26]);
  final Offset tip;

  /// Direction of travel in degrees, screen coordinates (y down), so -90 is up.
  final double angle;
  final double size;

  /// Two barbs swept back from the tip. Drawn as a stroked polyline rather
  /// than a filled triangle so it keeps the weight of the shaft it ends.
  List<Offset> get points {
    final a = angle * math.pi / 180;
    final back = <Offset>[];
    for (final d in const [140.0, -140.0]) {
      final b = a + d * math.pi / 180;
      back.add(
        Offset(tip.dx + size * math.cos(b), tip.dy + size * math.sin(b)),
      );
    }
    return [back.first, tip, back.last];
  }
}

class _Glyph {
  const _Glyph(this.strokes, this.heads, [this.dots = const []]);
  final List<List<Offset>> strokes;
  final List<_Head> heads;

  /// Filled discs — the roundabout island, and nothing else so far.
  final List<(Offset, double)> dots;
}

const _o = Offset.new;

final Map<k.ManeuverKind, _Glyph> _glyphs = {
  k.ManeuverKind.turnRight: _Glyph(
    [
      [_o(50, 92), _o(50, 45), _o(74, 45)],
    ],
    [const _Head(Offset(90, 45), 0)],
  ),
  k.ManeuverKind.turnLeft: _Glyph(
    [
      [_o(50, 92), _o(50, 45), _o(26, 45)],
    ],
    [const _Head(Offset(10, 45), 180)],
  ),
  k.ManeuverKind.slightRight: _Glyph(
    [
      [_o(50, 92), _o(50, 62), _o(74, 34)],
    ],
    [const _Head(Offset(82, 25), -49)],
  ),
  k.ManeuverKind.slightLeft: _Glyph(
    [
      [_o(50, 92), _o(50, 62), _o(26, 34)],
    ],
    [const _Head(Offset(18, 25), -131)],
  ),
  // Up, over the top and back down: a turn past ninety degrees does not read
  // as a corner, it reads as a hook.
  k.ManeuverKind.sharpRight: _Glyph(
    [
      [_o(50, 92), _o(50, 40), _o(66, 30), _o(78, 40), _o(78, 62)],
    ],
    [const _Head(Offset(78, 86), 90, 20)],
  ),
  k.ManeuverKind.sharpLeft: _Glyph(
    [
      [_o(50, 92), _o(50, 40), _o(34, 30), _o(22, 40), _o(22, 62)],
    ],
    [const _Head(Offset(22, 86), 90, 20)],
  ),
  k.ManeuverKind.uTurn: _Glyph(
    [
      [
        _o(66, 92),
        _o(66, 52),
        _o(62, 40),
        _o(50, 34),
        _o(38, 40),
        _o(34, 52),
        _o(34, 62),
      ],
    ],
    [const _Head(Offset(34, 80), 90)],
  ),
  k.ManeuverKind.merge: _Glyph(
    [
      [_o(62, 92), _o(62, 40)],
      [_o(28, 90), _o(34, 66), _o(48, 54), _o(58, 48)],
    ],
    [const _Head(Offset(62, 22), -90)],
  ),
  // The road you are on carries straight on; you peel off it. Drawing a second
  // arrowhead on the through-road said "both", which is the one thing an exit
  // instruction must not say.
  k.ManeuverKind.exit: _Glyph(
    [
      [_o(34, 92), _o(34, 26)],
      [_o(34, 64), _o(58, 42), _o(70, 32)],
    ],
    [const _Head(Offset(80, 23), -45)],
  ),
  // The path around the island, not a ring. A closed circle above a straight
  // stem is the male symbol, which is what the first draft looked like.
  k.ManeuverKind.roundabout: _Glyph(
    [
      [
        _o(50, 92),
        _o(50, 74),
        _o(38, 70),
        _o(30, 60),
        _o(32, 47),
        _o(42, 39),
        _o(55, 39),
        _o(64, 45),
        _o(72, 33),
      ],
    ],
    [const _Head(Offset(82, 21), -50)],
    [(Offset(50, 57), 7)],
  ),
  // A stop is a flag you leave again, drawn smaller than the destination's so
  // the two are not mistaken for each other at a glance.
  k.ManeuverKind.waypoint: _Glyph(
    [
      [_o(38, 92), _o(38, 34)],
      [_o(38, 36), _o(68, 45), _o(38, 54), _o(38, 36)],
    ],
    [],
    [(Offset(38, 26), 7)],
  ),
  k.ManeuverKind.arrive: _Glyph([
    [_o(34, 92), _o(34, 24)],
    [_o(34, 26), _o(76, 38), _o(34, 50), _o(34, 26)],
  ], []),
  k.ManeuverKind.depart: _Glyph(
    [
      [_o(50, 92), _o(50, 26)],
    ],
    [const _Head(Offset(50, 14), -90)],
  ),
};

final _straight = _Glyph(
  [
    [_o(50, 92), _o(50, 26)],
  ],
  [const _Head(Offset(50, 14), -90)],
);

class _ArrowPainter extends CustomPainter {
  _ArrowPainter(this.kind, this.color);
  final k.ManeuverKind? kind;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final glyph = _glyphs[kind] ?? _straight;
    final s = size.width / 100.0;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 12 * s
      // Round throughout: a mitred join on a sharp bend throws a spike, and
      // the shapes here bend hard on purpose.
      ..strokeCap = StrokeCap.round
      ..strokeJoin = StrokeJoin.round;

    Offset at(Offset p) => Offset(p.dx * s, p.dy * s);

    void stroke(List<Offset> points) {
      if (points.length < 2) return;
      final path = Path()..moveTo(at(points.first).dx, at(points.first).dy);
      for (final p in points.skip(1)) {
        path.lineTo(at(p).dx, at(p).dy);
      }
      canvas.drawPath(path, paint);
    }

    for (final (centre, radius) in glyph.dots) {
      canvas.drawCircle(
        at(centre),
        radius * s,
        Paint()
          ..color = color
          ..style = PaintingStyle.fill,
      );
    }
    for (final line in glyph.strokes) {
      stroke(line);
    }
    for (final head in glyph.heads) {
      stroke(head.points);
    }
  }

  @override
  bool shouldRepaint(_ArrowPainter old) =>
      old.kind != kind || old.color != color;
}
