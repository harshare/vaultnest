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
                child: PatternPad(onDrawn: drawn.add, enabled: enabled),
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
    await drawPattern(tester, [0, 2, 8, 6]);
    expect(drawn, ['pattern:0125876']);
  });

  testWidgets('visits each dot once and can pass over used ones', (
    tester,
  ) async {
    await pump(tester);
    await drawPattern(tester, [1, 0, 2]);
    expect(drawn, ['pattern:102']);
  });

  testWidgets('does not scroll the page while drawing', (tester) async {
    final scroll = await pump(tester);
    await drawPattern(tester, [6, 3, 0]);
    expect(scroll.offset, 0);
    expect(drawn, ['pattern:630']);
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
    expect(drawn, ['pattern:01']);

    await pump(tester, enabled: false);
    await drawPattern(tester, [0, 1, 2]);
    expect(drawn, hasLength(1));
  });
}
