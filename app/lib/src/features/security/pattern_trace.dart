import 'dart:ui';

import 'package:vault/src/features/security/pattern_pad.dart';

/// Works out which dots a finger draws through.
///
/// The finger touches a dot when it comes within [_reach] of it. On the 5x5
/// grid a slanted line touches dots it only passes: 1 by 2 steps go by
/// others at 0.45 of a cell, and 2 by 3 steps at 0.28. Such a dot is left
/// out if the finger went straight past it, rather than bending towards it.
///
/// The old 3x3 grid has a shorter reach, in which no exact line passes a
/// dot, so there every touched dot counts. It must keep working as it
/// always has.
///
/// What a stroke draws must not change: people with a pattern would have to
/// learn to draw it in another way.
class PatternTrace {
  PatternTrace(this.grid)
      : _cell = PatternPad.size / grid.side,
        _reach = grid == PatternGrid.threeByThree ? 0.3 : 0.4,
        _nearLine = grid == PatternGrid.threeByThree ? 0 : 0.5;

  /// How close to a dot the finger must come, in cells. Chosen with
  /// simulated drawings that miss their dots by 4 to 10 pixels.
  final double _reach;

  /// Dots further than this from a line, in cells, are not touched by
  /// mistake. 0 if no dot is.
  final double _nearLine;

  /// No line passes more dots than this within [_nearLine].
  static const int _mostPassed = 8;

  final PatternGrid grid;
  final double _cell;
  final List<_Touch> _touches = [];
  bool _onDot = false;

  /// Follows the finger to [position]. Returns whether it reached a dot.
  /// Call it in steps much smaller than a dot.
  bool moveTo(Offset position) {
    for (var dot = 0; dot < grid.length; dot++) {
      final distance = (PatternPad.centerOf(dot, grid) - position).distance;
      if (distance > _cell * _reach) continue;
      if (_onDot && _touches.last.dot == dot) {
        final touch = _touches.last;
        if (distance < touch.distance) {
          touch
            ..distance = distance
            ..closest = position;
        }
        return false;
      }
      _onDot = true;
      _touches.add(_Touch(dot, distance, position));
      return true;
    }
    _onDot = false;
    return false;
  }

  /// The dots drawn so far, in order. The last one touched always counts.
  List<int> get dots {
    final dots = <int>[];
    for (final dot in _withoutPassed()) {
      if (dots.contains(dot)) continue;
      if (dots.isNotEmpty) {
        // As on Android's lock screen, a line over dots includes them.
        for (final between in _between(dots.last, dot)) {
          if (!dots.contains(between)) dots.add(between);
        }
      }
      dots.add(dot);
    }
    return dots;
  }

  /// Finds the choice of dots whose lines fit the finger's path best.
  List<int> _withoutPassed() {
    final count = _touches.length;
    if (count == 0) return const [];
    final best = List<double>.filled(count, double.infinity)..[0] = 0;
    final previous = List<int>.filled(count, -1);
    for (var to = 1; to < count; to++) {
      final first = to - _mostPassed - 1;
      for (var from = to - 1; from >= 0 && from >= first; from--) {
        final cost = best[from] + _costOfLine(from, to);
        if (cost < best[to]) {
          best[to] = cost;
          previous[to] = from;
        }
      }
    }
    return [
      for (var i = count - 1; i >= 0; i = previous[i]) _touches[i].dot,
    ].reversed.toList();
  }

  /// How much worse one straight line between two touches fits than lines
  /// through every dot touched on the way: below 0 if it fits better, and
  /// infinite if one of those dots can't have been touched by mistake.
  double _costOfLine(int from, int to) {
    if (to == from + 1) return 0;
    final a = _touches[from];
    final b = _touches[to];
    if (a.dot == b.dot) return double.infinity;
    final start = PatternPad.centerOf(a.dot, grid);
    final end = PatternPad.centerOf(b.dot, grid);
    // People draw a line beside the dots, but also cut corners. Halfway
    // between the dots and the finger works best for both.
    final drawnStart = Offset.lerp(start, a.closest, 0.5)!;
    final drawnEnd = Offset.lerp(end, b.closest, 0.5)!;
    var cost = 0.0;
    for (final touch in _touches.getRange(from + 1, to)) {
      final dot = PatternPad.centerOf(touch.dot, grid);
      final away = _distanceToLine(dot, start, end);
      // Dots on the line belong to it, and stay.
      if (away.abs() > _cell * _nearLine || away.abs() < _cell * 0.01) {
        return double.infinity;
      }
      final line = end - start;
      final along = _dotProduct(dot - start, line);
      if (along <= 0 || along >= line.distanceSquared) return double.infinity;
      final bend = _distanceToLine(touch.closest, drawnStart, drawnEnd);
      cost += bend * bend - (bend - away) * (bend - away);
    }
    return cost;
  }

  /// Distance from the line through [a] and [b], negative on one side.
  static double _distanceToLine(Offset point, Offset a, Offset b) {
    final line = b - a;
    final to = point - a;
    return (to.dx * line.dy - to.dy * line.dx) / line.distance;
  }

  static double _dotProduct(Offset a, Offset b) => a.dx * b.dx + a.dy * b.dy;

  /// The dots that a straight line passes over on its way, in order.
  List<int> _between(int from, int to) {
    final side = grid.side;
    final steps = (to ~/ side - from ~/ side).gcd(to % side - from % side);
    return [
      for (var i = 1; i < steps; i++) from + (to - from) ~/ steps * i,
    ];
  }
}

/// One time the finger came to a dot, and the closest it got.
class _Touch {
  _Touch(this.dot, this.distance, this.closest);

  final int dot;
  double distance;
  Offset closest;
}
