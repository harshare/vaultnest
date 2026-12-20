import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/features/vault/vault_repository.dart';
import 'package:vault/src/features/vault/vault_state.dart';

import 'helpers/fakes.dart';

void main() {
  late FakeVaultRepository repo;
  late FakePhotoPicker picker;
  late ProviderContainer container;

  Future<void> pumpApp(WidgetTester tester) async {
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        photoPickerProvider.overrideWithValue(picker),
      ],
    );
    addTearDown(container.dispose);
    picker.autoLockSuspended =
        () => container.read(vaultStateProvider.notifier).autoLockSuspended;
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const VaultApp()),
    );
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String key, String text) =>
      tester.enterText(find.byKey(Key(key)), text);

  setUp(() {
    picker = FakePhotoPicker();
  });

  group('fresh install', () {
    setUp(() => repo = FakeVaultRepository());

    testWidgets('creates a vault, shows the phrase, imports and views a photo',
        (tester) async {
      await pumpApp(tester);
      expect(find.text('Create your vault'), findsOneWidget);

      await enter(tester, 'passphrase', 'a long passphrase');
      await enter(tester, 'confirm', 'a long passphrase');
      await tester.tap(find.text('Create vault'));
      await tester.pumpAndSettle();

      // Recovery phrase, shown once; Continue needs the checkbox.
      expect(find.text('Recovery phrase'), findsOneWidget);
      expect(find.text('1. abandon'), findsOneWidget);
      expect(find.text('24. actual'), findsOneWidget);
      final continueButton = find.widgetWithText(FilledButton, 'Continue');
      await tester.scrollUntilVisible(continueButton, 100);
      expect(tester.widget<FilledButton>(continueButton).onPressed, isNull);
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      await tester.tap(continueButton);
      await tester.pumpAndSettle();
      expect(container.read(pendingRecoveryPhraseProvider), isNull);

      // Home, then the empty grid.
      expect(find.text('Photos & videos'), findsOneWidget);
      await tester.tap(find.text('Photos & videos'));
      await tester.pumpAndSettle();
      expect(find.text('No photos yet'), findsOneWidget);

      // Import: the bytes go to the vault, then are wiped.
      final bytes = Uint8List.fromList(tinyPng);
      picker.queue.add(PickedPhoto(name: 'beach.png', bytes: bytes));
      await tester.tap(find.text('Import photo'));
      await tester.pumpAndSettle();
      expect(picker.autoLockSuspendedDuringPick, isTrue);
      expect(
        container.read(vaultStateProvider.notifier).autoLockSuspended,
        isFalse,
      );
      expect(repo.importedNames, ['beach.png']);
      expect(repo.items.values.single, tinyPng);
      expect(bytes.every((b) => b == 0), isTrue, reason: 'bytes wiped');
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('No photos yet'), findsNothing);

      // Viewer.
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('photo')), findsOneWidget);
    });

    testWidgets('rejects short and mismatched passphrases', (tester) async {
      await pumpApp(tester);

      await enter(tester, 'passphrase', 'short');
      await enter(tester, 'confirm', 'short');
      await tester.tap(find.text('Create vault'));
      await tester.pump();
      expect(find.text('Use at least 8 characters.'), findsOneWidget);

      await enter(tester, 'passphrase', 'a long passphrase');
      await enter(tester, 'confirm', 'a different one');
      await tester.tap(find.text('Create vault'));
      await tester.pump();
      expect(find.text("The passphrases don't match."), findsOneWidget);
      expect(repo.passphrase, isNull);
    });
  });

  group('existing vault', () {
    setUp(() => repo = FakeVaultRepository(passphrase: 'open sesame'));

    testWidgets('wrong passphrase stays locked, right one unlocks',
        (tester) async {
      await pumpApp(tester);
      expect(find.text('Vault locked'), findsOneWidget);

      await enter(tester, 'passphrase', 'open sesame!');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wrong passphrase.'), findsOneWidget);
      expect(container.read(vaultStateProvider).value, VaultState.locked);

      await enter(tester, 'passphrase', 'open sesame');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Photos & videos'), findsOneWidget);
      expect(container.read(vaultStateProvider).value, VaultState.unlocked);
    });

    testWidgets('lock button locks and returns to the unlock screen',
        (tester) async {
      repo.items['0' * 32] = tinyPng;
      await pumpApp(tester);
      await enter(tester, 'passphrase', 'open sesame');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Photos & videos'));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);

      await tester.tap(find.byTooltip('Lock vault'));
      await tester.pumpAndSettle();
      expect(repo.lockCalls, 1);
      expect(repo.unlocked, isFalse);
      expect(find.text('Vault locked'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
    });

    testWidgets('refresh picks up an unlock done outside Dart', (tester) async {
      await pumpApp(tester);
      repo.unlocked = true; // e.g. native biometric unlock
      container.read(vaultStateProvider.notifier).refresh();
      await tester.pumpAndSettle();
      expect(find.text('Photos & videos'), findsOneWidget);
    });
  });
}
