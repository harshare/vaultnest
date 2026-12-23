import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/features/security/pattern_trace.dart';

void main() {
  /// Draws through [points], given in cells from the centre of dot 0.
  List<int> draw(PatternGrid grid, List<Offset> points) {
    final cell = PatternPad.size / grid.side;
    final trace = PatternTrace(grid);
    for (var i = 1; i < points.length; i++) {
      for (var step = 0; step <= 100; step++) {
        final at = Offset.lerp(points[i - 1], points[i], step / 100)!;
        trace.moveTo((at + const Offset(0.5, 0.5)) * cell);
      }
    }
    return trace.dots;
  }

  Offset place(PatternGrid grid, int dot) =>
      Offset((dot % grid.side).toDouble(), (dot ~/ grid.side).toDouble());

  /// Every pair of dots, with the dots that lie exactly between them.
  Iterable<List<int>> lines(PatternGrid grid) sync* {
    for (var from = 0; from < grid.length; from++) {
      for (var to = 0; to < grid.length; to++) {
        if (from == to) continue;
        final a = place(grid, from);
        final line = place(grid, to) - a;
        final between = [
          for (var dot = 0; dot < grid.length; dot++)
            if (dot != from && dot != to)
              if (place(grid, dot) - a case final way
                  when way.dx * line.dy == way.dy * line.dx &&
                      way.dx * line.dx + way.dy * line.dy > 0 &&
                      way.distance < line.distance)
                dot,
        ]..sort(
            (x, y) => (place(grid, x) - a)
                .distance
                .compareTo((place(grid, y) - a).distance),
          );
        yield [from, ...between, to];
      }
    }
  }

  const five = PatternGrid.fiveByFive;

  for (final grid in PatternGrid.values) {
    test('every straight line on ${grid.name} is only its own dots', () {
      for (final line in lines(grid)) {
        final ends = [place(grid, line.first), place(grid, line.last)];
        expect(draw(grid, ends), line);
      }
    });
  }

  bool isLongSlant(List<int> line) => five.hasLongSlant(five.encode(line));

  for (final (name, slants, far) in [
    ('a fifth of a cell off', false, 0.2),
    ('slightly off, on a long slanted line', true, 0.05),
  ]) {
    test('also when both ends are $name', () {
      final off = [
        Offset(far, 0),
        Offset(-far, 0),
        Offset(0, far),
        Offset.zero,
      ];
      for (final line in lines(five).where((l) => isLongSlant(l) == slants)) {
        for (final start in off) {
          for (final end in off) {
            expect(
              draw(five, [
                place(five, line.first) + start,
                place(five, line.last) + end,
              ]),
              line,
            );
          }
        }
      }
    });
  }

  test('a dot the finger bends towards counts, however close the line', () {
    // Each middle dot is one that the straight line only passes.
    for (final dots in [
      [0, 1, 8],
      [0, 6, 13],
      [0, 1, 9],
      [0, 6, 19],
      [0, 6, 12, 19],
      [0, 7, 13, 19],
    ]) {
      expect(draw(five, [for (final dot in dots) place(five, dot)]), dots);
    }
  });

  test('more than nine in ten sloppy drawings are read right', () {
    final random = Random(5);
    double off() => random.nextDouble() * 0.4 - 0.2;
    // The old grid is only checked on neighbours, as it always was.
    for (final (grid, longest) in [
      (PatternGrid.threeByThree, 1),
      (five, 1),
      (five, 2),
    ]) {
      var right = 0;
      for (var i = 0; i < 1000; i++) {
        final dots = [random.nextInt(grid.length)];
        for (var tries = 0; dots.length < 7; tries++) {
          if (tries == 200) {
            dots.removeRange(1, dots.length); // a dead end
            tries = 0;
          }
          final next = random.nextInt(grid.length);
          final way = place(grid, next) - place(grid, dots.last);
          if (dots.contains(next)) continue;
          if (max(way.dx.abs(), way.dy.abs()) > longest) continue;
          // Leaves out jumps over a dot.
          if (way.dx % 2 == 0 && way.dy % 2 == 0) continue;
          dots.add(next);
        }
        final read = draw(grid, [
          for (final dot in dots) place(grid, dot) + Offset(off(), off()),
        ]);
        if (listEquals(read, dots)) right++;
      }
      expect(right, greaterThan(930), reason: '${grid.name}, $longest');
    }
  });

  test('only slanted lines longer than 1 by 2 steps count as long', () {
    for (final (dots, long) in [
      ([0, 7], false), // 1 by 2
      ([0, 7, 14], false), // 2 by 4, over a dot
      ([0, 1, 2, 3, 4, 8, 12, 16, 20], false), // row and diagonal
      ([0, 8], true), // 1 by 3
      ([20, 1], true), // 4 by 1
      ([0, 1, 13, 18], false),
      ([1, 0, 13], true), // 2 by 3
      ([24, 5], true), // 3 by 4
    ]) {
      expect(isLongSlant(dots), long, reason: '$dots');
    }
  });

  test('says when the finger reaches a dot', () {
    final trace = PatternTrace(five);
    expect(trace.dots, isEmpty);
    expect(trace.moveTo(PatternPad.centerOf(6)), isTrue);
    expect(trace.moveTo(PatternPad.centerOf(6)), isFalse);
    expect(trace.moveTo(Offset.zero), isFalse);
    expect(trace.dots, [6]);
  });
}
