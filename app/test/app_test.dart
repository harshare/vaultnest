import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/unlock/recovery_phrase.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import 'fake_photo_picker.dart';
import 'fake_vault_repository.dart';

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
    picker.autoLockSuspended = () =>
        container.read(vaultControllerProvider.notifier).autoLockSuspended;
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const VaultApp()),
    );
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String key, String text) =>
      tester.enterText(find.byKey(Key(key)), text);

  Future<void> unlock(WidgetTester tester) async {
    await enter(tester, 'passphrase', 'correct horse');
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
  }

  setUp(() => picker = FakePhotoPicker());

  group('fresh install', () {
    setUp(() {
      repo = FakeVaultRepository(hasVault: false, thumbnail: tinyPng);
    });

    testWidgets('creates a vault, shows the phrase, imports and views a photo',
        (
      tester,
    ) async {
      await pumpApp(tester);
      expect(find.text('Create your vault'), findsOneWidget);

      await enter(tester, 'passphrase', 'a long passphrase');
      await enter(tester, 'confirm', 'a long passphrase');
      await tester.tap(find.text('Create vault'));
      await tester.pumpAndSettle();
      expect(repo.passphrase, 'a long passphrase');

      // Recovery phrase, shown once; Continue needs the checkbox.
      expect(find.text('Recovery phrase'), findsOneWidget);
      expect(find.text('1. word1'), findsOneWidget);
      expect(find.text('24. word24'), findsOneWidget);
      await tester.tap(find.byType(Checkbox));
      await tester.pump();
      final continueButton = find.widgetWithText(FilledButton, 'Continue');
      await tester.scrollUntilVisible(continueButton, 100);
      await tester.tap(continueButton);
      await tester.pumpAndSettle();
      expect(container.read(pendingRecoveryPhraseProvider), isNull);

      // Home, then the empty grid.
      await tester.tap(find.text('Photos & videos'));
      await tester.pumpAndSettle();
      expect(find.text('No photos yet'), findsOneWidget);

      // Import, with auto-lock suspended only while the picker is open.
      picker.queue.add(
        PickedPhoto(name: 'beach.png', bytes: Uint8List.fromList(tinyPng)),
      );
      await tester.tap(find.text('Import photo'));
      await tester.pumpAndSettle();
      expect(picker.autoLockSuspendedDuringPick, isTrue);
      expect(
        container.read(vaultControllerProvider.notifier).autoLockSuspended,
        isFalse,
      );
      expect(repo.importedNames, ['beach.png']);
      expect(find.text('Photo imported'), findsOneWidget);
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
      expect(repo.hasVault, isFalse);
    });
  });

  group('existing vault', () {
    setUp(() => repo = FakeVaultRepository(thumbnail: tinyPng));

    testWidgets('wrong passphrase stays locked, right one unlocks', (
      tester,
    ) async {
      await pumpApp(tester);
      expect(find.text('Vault locked'), findsOneWidget);

      await enter(tester, 'passphrase', 'wrong horse');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wrong passphrase.'), findsOneWidget);
      expect(container.read(vaultControllerProvider), isA<VaultLocked>());

      await unlock(tester);
      expect(find.text('Photos & videos'), findsOneWidget);
      expect(find.text('Recovery phrase'), findsNothing);
      expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
    });

    testWidgets('lock button locks and returns to the unlock screen', (
      tester,
    ) async {
      await pumpApp(tester);
      await unlock(tester);
      picker.queue.add(PickedPhoto(name: 'a.png', bytes: tinyPng));
      await tester.tap(find.text('Photos & videos'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import photo'));
      await tester.pumpAndSettle();
      expect(find.byType(Image), findsOneWidget);

      await tester.tap(find.byTooltip('Lock vault'));
      await tester.pumpAndSettle();
      expect(repo.lockCalls, 1);
      expect(repo.isUnlocked, isFalse);
      expect(find.text('Vault locked'), findsOneWidget);
      expect(find.byType(Image), findsNothing);
    });

    group('deleting', () {
      Future<void> openGridWith(WidgetTester tester, int count) async {
        await pumpApp(tester);
        await unlock(tester);
        await tester.tap(find.text('Photos & videos'));
        await tester.pumpAndSettle();
        for (var i = 0; i < count; i++) {
          picker.queue.add(
            PickedPhoto(name: '$i.png', bytes: Uint8List.fromList(tinyPng)),
          );
          await tester.tap(find.text('Import photo'));
          await tester.pumpAndSettle();
        }
        expect(find.byType(Image), findsNWidgets(count));
      }

      Finder tile(int i) => find.byKey(Key('tile-item$i'));

      Future<int> stored() async => (await repo.list()).length;

      testWidgets('from the viewer, after confirming', (tester) async {
        await openGridWith(tester, 2);
        await tester.tap(tile(0));
        await tester.pumpAndSettle();

        // Cancelling keeps the photo and stays in the viewer.
        await tester.tap(find.byTooltip('Delete photo'));
        await tester.pumpAndSettle();
        expect(find.text('Delete photo?'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(await stored(), 2);
        expect(find.byKey(const Key('photo')), findsOneWidget);

        await tester.tap(find.byTooltip('Delete photo'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        expect(await stored(), 1);
        expect(find.text('Photo deleted'), findsOneWidget);
        expect(find.byKey(const Key('photo')), findsNothing);
        expect(tile(0), findsNothing);
        expect(tile(1), findsOneWidget);
      });

      testWidgets('several at once from the grid', (tester) async {
        await openGridWith(tester, 3);
        await tester.longPress(tile(0));
        await tester.pumpAndSettle();
        expect(find.text('1 selected'), findsOneWidget);
        await tester.tap(tile(2));
        await tester.pumpAndSettle();
        expect(find.text('2 selected'), findsOneWidget);

        await tester.tap(find.byTooltip('Delete selected'));
        await tester.pumpAndSettle();
        expect(find.text('Delete 2 photos?'), findsOneWidget);
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        expect(await stored(), 1);
        expect(find.text('2 photos deleted'), findsOneWidget);
        expect(find.text('Photos'), findsOneWidget);
        expect(tile(1), findsOneWidget);
      });

      testWidgets('back and close leave selection without deleting', (
        tester,
      ) async {
        await openGridWith(tester, 1);
        await tester.tap(find.text('Select'));
        await tester.pumpAndSettle();
        expect(find.text('0 selected'), findsOneWidget);
        await tester.tap(find.byTooltip('Cancel selection'));
        await tester.pumpAndSettle();
        expect(find.text('Photos'), findsOneWidget);

        await tester.longPress(tile(0));
        await tester.pumpAndSettle();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('Photos'), findsOneWidget);
        expect(tile(0), findsOneWidget);
        expect(await stored(), 1);
      });

      testWidgets('reports failures and keeps those photos selected', (
        tester,
      ) async {
        await openGridWith(tester, 2);
        repo.undeletable.add('item1');
        await tester.longPress(tile(0));
        await tester.pumpAndSettle();
        await tester.tap(tile(1));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Delete selected'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Delete'));
        await tester.pumpAndSettle();
        expect(find.text("1 of 2 photos couldn't be deleted."), findsOneWidget);
        expect(tile(0), findsNothing);
        expect(tile(1), findsOneWidget);
        expect(find.text('1 selected'), findsOneWidget);
      });

      testWidgets('locking with the dialog open deletes nothing', (
        tester,
      ) async {
        await openGridWith(tester, 1);
        await tester.longPress(tile(0));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Delete selected'));
        await tester.pumpAndSettle();
        await container.read(vaultControllerProvider.notifier).lock();
        await tester.pumpAndSettle();
        expect(find.text('Vault locked'), findsOneWidget);
        expect(find.text('Delete photo?'), findsNothing);

        await unlock(tester);
        expect(await stored(), 1);
      });
    });

    testWidgets('going to the background locks', (tester) async {
      await pumpApp(tester);
      await unlock(tester);
      for (final s in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
        await tester.pump();
      }
      for (final s in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(s);
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.text('Vault locked'), findsOneWidget);
    });
  });
}
