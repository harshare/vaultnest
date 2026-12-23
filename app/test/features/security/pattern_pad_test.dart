import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/pattern_pad.dart';

import '../../pump_vault_app.dart';

void main() {
  late List<String> drawn;

  setUp(() => drawn = []);

  Future<ScrollController> pump(
    WidgetTester tester, {
    bool enabled = true,
    PatternGrid grid = PatternGrid.fiveByFive,
    double? width,
  }) async {
    final scroll = ScrollController();
    addTearDown(scroll.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SingleChildScrollView(
            controller: scroll,
            child: SizedBox(
              height: 2000,
              child: Align(
                alignment: Alignment.topCenter,
                child: SizedBox(
                  width: width,
                  child: PatternPad(
                    onDrawn: drawn.add,
                    enabled: enabled,
                    grid: grid,
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
    return scroll;
  }

  testWidgets('one fast stroke catches every dot on the way', (tester) async {
    await pump(tester);
    await drawPattern(tester, [0, 4, 24, 20]);
    expect(drawn, ['pattern5:abcdejotyxwvu']);
  });

  testWidgets('visits each dot once and can pass over used ones', (
    tester,
  ) async {
    await pump(tester);
    await drawPattern(tester, [2, 1, 0, 4]);
    expect(drawn, ['pattern5:cbade']);
  });

  testWidgets('a jump over several dots includes them in order', (
    tester,
  ) async {
    await pump(tester);
    // Dots 24 and 0 are at opposite corners. The
    // finger goes around the grid, so it touches nothing on the way.
    final origin = tester.getTopLeft(find.byType(PatternPad));
    final gesture = await tester.startGesture(
      origin + PatternPad.centerOf(24),
    );
    const outside = PatternPad.size + 10;
    for (final way in [
      const Offset(outside, outside),
      const Offset(-10, outside),
      const Offset(-10, -10),
      PatternPad.centerOf(0),
    ]) {
      await gesture.moveTo(origin + way);
    }
    await gesture.up();
    expect(drawn, ['pattern5:ysmga']);
  });

  testWidgets('the old grid keeps the form that existing vaults use', (
    tester,
  ) async {
    await pump(tester, grid: PatternGrid.threeByThree);
    await drawPattern(tester, [0, 2, 8, 6], grid: PatternGrid.threeByThree);
    expect(drawn, ['pattern:0125876']);
  });

  testWidgets('shrinks on a narrow screen and still finds the dots', (
    tester,
  ) async {
    await pump(tester, width: 240);
    final origin = tester.getTopLeft(find.byType(PatternPad));
    final gesture = await tester.startGesture(
      origin + PatternPad.centerOf(0) * 0.8,
    );
    await gesture.moveTo(origin + PatternPad.centerOf(24) * 0.8);
    await gesture.up();
    expect(drawn, ['pattern5:agmsy']);
  });

  testWidgets('does not scroll the page while drawing', (tester) async {
    final scroll = await pump(tester);
    await drawPattern(tester, [10, 5, 0]);
    expect(scroll.offset, 0);
    expect(drawn, ['pattern5:kfa']);
  });

  testWidgets(
      'ignores touches off the dots, a second finger, and all input '
      'while disabled', (tester) async {
    await pump(tester);
    final origin = tester.getTopLeft(find.byType(PatternPad));
    await tester.tapAt(origin + const Offset(2, 2));
    expect(drawn, isEmpty);

    final first = await tester.startGesture(origin + PatternPad.centerOf(0));
    final second = await tester.startGesture(origin + PatternPad.centerOf(8));
    await second.up();
    expect(drawn, isEmpty);
    await first.moveTo(origin + PatternPad.centerOf(1));
    await first.up();
    expect(drawn, ['pattern5:ab']);

    await pump(tester, enabled: false);
    await drawPattern(tester, [0, 1, 2]);
    expect(drawn, hasLength(1));
  });
}
