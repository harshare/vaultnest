import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/about/legal_text.dart';
import 'package:vault/src/features/unlock/unlock_screen.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  test('the policy in the app is the one in docs', () {
    expect(
      File('assets/privacy-policy.md').readAsStringSync(),
      File('../docs/privacy-policy.md').readAsStringSync(),
      reason: 'In app/: cp ../docs/privacy-policy.md assets/privacy-policy.md',
    );
  });

  group('legal text', () {
    /// The paragraphs on the screen, as plain text.
    Future<List<String>> show(WidgetTester tester, String markdown) async {
      await tester.pumpWidget(
        MaterialApp(
          home: SingleChildScrollView(child: LegalText(markdown)),
        ),
      );
      return [
        for (final text in tester.widgetList<Text>(find.byType(Text)))
          text.textSpan!.toPlainText(),
      ];
    }

    testWidgets('reads headings, lists, quotes and links', (tester) async {
      expect(
        await show(tester, '''
# Title

> **Draft** for [a lawyer].
> Second line

## Next
First `line`
second line

- One **bold** thing
  that goes on
- See [this](https://example.com/a).

1. First
2. Second'''),
        [
          'Title',
          'Draft for [a lawyer]. Second line',
          'Next',
          'First line second line',
          '• One bold thing that goes on',
          '• See this (https://example.com/a).',
          '1. First',
          '2. Second',
        ],
      );
    });

    testWidgets('puts the cells of a table below each other', (tester) async {
      expect(
        await show(tester, '''
| What | How | When |
|---|:-:|---|
| Photos | **Encrypted** | Always |
| Names | The same | |'''),
        [
          'Photos',
          'How: Encrypted',
          'When: Always',
          'Names',
          'How: The same',
          'When: ',
        ],
      );
    });

    testWidgets('loses no word of the policy', (tester) async {
      final policy = File('../docs/privacy-policy.md').readAsStringSync();
      final shown = (await show(tester, policy)).join(' ');
      final words = RegExp(r"[\w'’]+").allMatches(policy).map((m) => m[0]!);
      expect(words.length, greaterThan(500));
      expect(
        words.toSet().where((word) => !shown.contains(word)),
        isEmpty,
      );
      expect(shown, isNot(contains('**')));
      expect(shown, isNot(contains('|')));
    });
  });

  group('from the menu', () {
    Future<void> open(
      WidgetTester tester,
      String title, {
      String? policy,
    }) async {
      final repository = FakeVaultRepository();
      final container = await pumpVaultApp(
        tester,
        repository,
        FakeBiometrics()..repository = repository,
        policy: policy,
      );
      await container
          .read(vaultControllerProvider.notifier)
          .unlock(repository.passphrase);
      await tester.pumpAndSettle();
      await tapInMenu(tester, title);
      addTearDown(
        () => container.read(vaultControllerProvider.notifier).lock(),
      );
    }

    testWidgets('the privacy policy opens', (tester) async {
      // Files are only read outside of the test's fake time.
      final policy = await tester.runAsync(
        () => rootBundle.loadString('assets/privacy-policy.md'),
      );
      await open(tester, 'Privacy policy', policy: policy);
      expect(find.byType(LegalText), findsOneWidget);
      expect(find.text('In short'), findsOneWidget);
    });

    testWidgets('the licences open, and go when the vault locks',
        (tester) async {
      LicenseRegistry.reset();
      LicenseRegistry.addLicense(
        () => Stream.value(
          const LicenseEntryWithLineBreaks(['argon2'], 'Free to use.'),
        ),
      );
      addTearDown(LicenseRegistry.reset);
      await open(tester, 'Licences');
      expect(find.text('Vaultberry'), findsOneWidget);
      // Flutter's own texts say "Licenses".
      expect(find.widgetWithText(AppBar, 'Licences'), findsOneWidget);
      expect(find.text('1 licence.'), findsOneWidget);
      expect(
        find.textContaining(RegExp('license', caseSensitive: false)),
        findsNothing,
      );
      await tester.tap(find.text('argon2'));
      await tester.pumpAndSettle();
      expect(find.text('Free to use.'), findsOneWidget);

      final container = ProviderScope.containerOf(
        tester.element(find.text('Free to use.')),
      );
      await container.read(vaultControllerProvider.notifier).lock();
      await tester.pumpAndSettle();
      expect(find.byType(UnlockScreen), findsOneWidget);
      expect(find.text('Free to use.', skipOffstage: false), findsNothing);
    });
  });
}
