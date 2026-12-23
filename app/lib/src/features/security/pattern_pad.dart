import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

/// A grid of dots, and the secret a pattern drawn on it stands for.
/// `vault_core::strength` describes both forms; changing one would lock out
/// existing vaults.
enum PatternGrid {
  /// Dots `a` to `y`, left to right and top to bottom: `pattern5:bfgmlqr`.
  fiveByFive(5, 'pattern5:', 'abcdefghijklmnopqrstuvwxy'),

  /// Only for vaults whose pattern is from before the grid had 5x5 dots:
  /// `pattern:1652840`.
  threeByThree(3, 'pattern:', '012345678');

  const PatternGrid(this.side, this._prefix, this._names);

  /// Dots along one side.
  final int side;
  final String _prefix;
  final String _names;

  int get length => side * side;

  /// The secret for [dots], numbered from 0 at the top left.
  String encode(List<int> dots) =>
      '$_prefix${dots.map((dot) => _names[dot]).join()}';
}

/// Number of dots in an encoded pattern.
int patternLength(String encoded) => encoded.length - encoded.indexOf(':') - 1;

/// A grid of dots to draw an unlock pattern on. The pattern is a secret: it
/// is held only while a finger is down, and never logged.
class PatternPad extends StatefulWidget {
  const PatternPad({
    required this.onDrawn,
    this.enabled = true,
    this.grid = PatternGrid.fiveByFive,
    super.key,
  });

  /// Called with the encoded pattern when the finger lifts.
  final ValueChanged<String> onDrawn;
  final bool enabled;
  final PatternGrid grid;

  /// Width and height, unless there is less room.
  static const double size = 300;

  /// Centre of a dot, from the pad's top left.
  static Offset centerOf(
    int dot, [
    PatternGrid grid = PatternGrid.fiveByFive,
  ]) =>
      Offset(dot % grid.side + 0.5, dot ~/ grid.side + 0.5) *
      (size / grid.side);

  @override
  State<PatternPad> createState() => _PatternPadState();
}

class _PatternPadState extends State<PatternPad> {
  double get _cell => PatternPad.size / widget.grid.side;

  final List<int> _dots = [];
  int? _pointer;
  Offset _finger = Offset.zero;

  @override
  void didUpdateWidget(PatternPad oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!widget.enabled || widget.grid != oldWidget.grid) _reset();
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
    final encoded = _dots.isEmpty ? null : widget.grid.encode(_dots);
    setState(_reset);
    if (encoded != null) widget.onDrawn(encoded);
  }

  void _cancel(PointerCancelEvent event) {
    if (event.pointer == _pointer) setState(_reset);
  }

  void _touch(Offset position) {
    for (var dot = 0; dot < widget.grid.length; dot++) {
      if (_dots.contains(dot)) continue;
      final center = PatternPad.centerOf(dot, widget.grid);
      if ((center - position).distance > _cell * 0.3) continue;
      if (_dots.isNotEmpty) {
        // As on Android's lock screen, a line over dots includes them.
        _dots.addAll(
          _between(_dots.last, dot).where((dot) => !_dots.contains(dot)),
        );
      }
      _dots.add(dot);
      unawaited(HapticFeedback.selectionClick());
      return;
    }
  }

  /// The dots that a straight line passes over on its way, in order.
  List<int> _between(int from, int to) {
    final side = widget.grid.side;
    final steps = (to ~/ side - from ~/ side).gcd(to % side - from % side);
    return [
      for (var i = 1; i < steps; i++) from + (to - from) ~/ steps * i,
    ];
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    final side = widget.grid.side;
    return Semantics(
      label: 'Pattern grid, $side by $side dots. Draw to connect them.',
      enabled: widget.enabled,
      child: FittedBox(
        fit: BoxFit.scaleDown,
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
                grid: widget.grid,
                dots: List.of(_dots),
                finger: _pointer == null ? null : _finger,
                idle: widget.enabled ? scheme.outline : scheme.outlineVariant,
                active: scheme.primary,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _PatternPainter extends CustomPainter {
  const _PatternPainter({
    required this.grid,
    required this.dots,
    required this.finger,
    required this.idle,
    required this.active,
  });

  final PatternGrid grid;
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
    final points = [for (final dot in dots) PatternPad.centerOf(dot, grid)];
    if (finger case final finger? when dots.isNotEmpty) points.add(finger);
    for (var i = 1; i < points.length; i++) {
      canvas.drawLine(points[i - 1], points[i], line);
    }
    final cell = size.width / grid.side;
    for (var dot = 0; dot < grid.length; dot++) {
      final on = dots.contains(dot);
      canvas.drawCircle(
        PatternPad.centerOf(dot, grid),
        cell * (on ? 0.15 : 0.1),
        Paint()..color = on ? active : idle,
      );
    }
  }

  @override
  bool shouldRepaint(_PatternPainter old) =>
      old.grid != grid ||
      !listEquals(old.dots, dots) ||
      old.finger != finger ||
      old.idle != idle ||
      old.active != active;
}
