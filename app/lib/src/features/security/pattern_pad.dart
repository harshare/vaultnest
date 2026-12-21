import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

const _side = 3;

/// The secret a drawn pattern stands for, e.g. `pattern:0124678`. Dots are
/// numbered 0 to 8, left to right and top to bottom. `vault_core::strength`
/// checks this format; changing it would lock out existing vaults.
String encodePattern(List<int> dots) => 'pattern:${dots.join()}';

/// Number of dots in an encoded pattern.
int patternLength(String encoded) => encoded.length - 'pattern:'.length;

/// A 3x3 grid of dots to draw an unlock pattern on. The pattern is a
/// secret: it is held only while a finger is down, and never logged.
class PatternPad extends StatefulWidget {
  const PatternPad({required this.onDrawn, this.enabled = true, super.key});

  /// Called with the encoded pattern when the finger lifts.
  final ValueChanged<String> onDrawn;
  final bool enabled;

  static const double size = 260;

  /// Centre of a dot, from the pad's top left.
  static Offset centerOf(int dot) =>
      Offset(dot % _side + 0.5, dot ~/ _side + 0.5) * (size / _side);

  @override
  State<PatternPad> createState() => _PatternPadState();
}

class _PatternPadState extends State<PatternPad> {
  static const double _cell = PatternPad.size / _side;
  static const double _reach = _cell * 0.3;

  final List<int> _dots = [];
  int? _pointer;
  Offset _finger = Offset.zero;

  @override
  void didUpdateWidget(PatternPad oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled) _reset();
  }

  void _reset() {
    _dots.clear();
    _pointer = null;
  }

  void _down(PointerDownEvent event) {
    if (!widget.enabled || _pointer != null) return;
    setState(() {
      _reset();
      _pointer = event.pointer;
      _finger = event.localPosition;
      _touch(_finger);
    });
  }

  void _move(PointerMoveEvent event) {
    if (event.pointer != _pointer) return;
    setState(() {
      // A quick stroke can jump past a dot between two events.
      final from = _finger;
      final steps =
          ((event.localPosition - from).distance / (_cell / 8)).ceil();
      for (var i = 1; i <= steps; i++) {
        _touch(Offset.lerp(from, event.localPosition, i / steps)!);
      }
      _finger = event.localPosition;
    });
  }

  void _up(PointerUpEvent event) {
    if (event.pointer != _pointer) return;
    final encoded = _dots.isEmpty ? null : encodePattern(_dots);
    setState(_reset);
    if (encoded != null) widget.onDrawn(encoded);
  }

  void _cancel(PointerCancelEvent event) {
    if (event.pointer == _pointer) setState(_reset);
  }

  void _touch(Offset position) {
    for (var dot = 0; dot < _side * _side; dot++) {
      if (_dots.contains(dot)) continue;
      if ((PatternPad.centerOf(dot) - position).distance > _reach) continue;
      if (_dots.isNotEmpty) {
        // As on Android's lock screen, a line over a dot includes it.
        final between = _between(_dots.last, dot);
        if (between != null && !_dots.contains(between)) _dots.add(between);
      }
      _dots.add(dot);
      unawaited(HapticFeedback.selectionClick());
      return;
    }
  }

  static int? _between(int a, int b) {
    final rows = (a ~/ _side - b ~/ _side).abs();
    final columns = (a % _side - b % _side).abs();
    return rows.isEven && columns.isEven ? (a + b) ~/ 2 : null;
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return Semantics(
      label: 'Pattern grid, 3 by 3 dots. Draw to connect them.',
      enabled: widget.enabled,
      // Takes the drag, so the page doesn't scroll while drawing.
      child: RawGestureDetector(
        gestures: {
          EagerGestureRecognizer:
              GestureRecognizerFactoryWithHandlers<EagerGestureRecognizer>(
            EagerGestureRecognizer.new,
            (_) {},
          ),
        },
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: _up,
          onPointerCancel: _cancel,
          child: CustomPaint(
            size: const Size.square(PatternPad.size),
            painter: _PatternPainter(
              dots: List.of(_dots),
              finger: _pointer == null ? null : _finger,
              idle: widget.enabled ? scheme.outline : scheme.outlineVariant,
              active: scheme.primary,
            ),
          ),
        ),
      ),
    );
  }
}

class _PatternPainter extends CustomPainter {
  const _PatternPainter({
    required this.dots,
    required this.finger,
    required this.idle,
    required this.active,
  });

  final List<int> dots;
  final Offset? finger;
  final Color idle;
  final Color active;

  @override
  void paint(Canvas canvas, Size size) {
    final line = Paint()
      ..color = active
      ..strokeWidth = 6
      ..strokeCap = StrokeCap.round;
    final points = [for (final dot in dots) PatternPad.centerOf(dot)];
    if (finger case final finger? when dots.isNotEmpty) points.add(finger);
    for (var i = 1; i < points.length; i++) {
      canvas.drawLine(points[i - 1], points[i], line);
    }
    for (var dot = 0; dot < _side * _side; dot++) {
      final on = dots.contains(dot);
      canvas.drawCircle(
        PatternPad.centerOf(dot),
        on ? 12 : 8,
        Paint()..color = on ? active : idle,
      );
    }
  }

  @override
  bool shouldRepaint(_PatternPainter old) =>
      !listEquals(old.dots, dots) ||
      old.finger != finger ||
      old.idle != idle ||
      old.active != active;
}
