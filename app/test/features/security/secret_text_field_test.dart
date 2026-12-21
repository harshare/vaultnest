import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/secret_text_field.dart';

void main() {
  testWidgets('secret fields keep secrets off the keyboard and clipboard', (
    tester,
  ) async {
    final controller = TextEditingController();
    addTearDown(controller.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SecretTextField(controller: controller, label: 'Passphrase'),
        ),
      ),
    );

    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.obscureText, isTrue);
    expect(field.autocorrect, isFalse);
    expect(field.enableSuggestions, isFalse);
    expect(field.enableIMEPersonalizedLearning, isFalse);
    expect(field.enableInteractiveSelection, isFalse);
    expect(field.contextMenuBuilder, isNull);
    expect(field.autofillHints, isNull);
    expect(field.keyboardType, TextInputType.visiblePassword);

    // The platform text-input config carries the same flags to the IME.
    await tester.showKeyboard(find.byType(TextField));
    final config = tester.testTextInput.setClientArgs!;
    final inputType = config['inputType'] as Map<String, dynamic>;
    expect(inputType['name'], 'TextInputType.visiblePassword');
    expect(config['obscureText'], isTrue);
    expect(config['autocorrect'], isFalse);
    expect(config['enableSuggestions'], isFalse);
    expect(config['enableIMEPersonalizedLearning'], isFalse);
  });

  testWidgets('copy is not possible from a secret field', (tester) async {
    final controller = TextEditingController(text: 'hunter2 hunter2');
    addTearDown(controller.dispose);
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          clipboard = (call.arguments as Map)['text'] as String?;
        }
        return null;
      },
    );
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: SecretTextField(
            controller: controller,
            label: 'Recovery phrase',
            obscureText: false,
          ),
        ),
      ),
    );
    await tester.longPress(find.byType(TextField));
    await tester.pumpAndSettle();
    expect(find.text('Copy'), findsNothing);
    expect(find.text('Paste'), findsNothing);

    await tester.tap(find.byType(TextField));
    await tester.sendKeyDownEvent(LogicalKeyboardKey.control);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.control);
    await tester.pump();
    expect(clipboard, isNull);
  });
}
