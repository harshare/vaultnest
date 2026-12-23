import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/disguise/calculator_screen.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import 'fake_biometrics.dart';
import 'fake_media.dart';
import 'fake_vault_repository.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeMediaTransfer transfer;
  late ProviderContainer container;

  Future<void> pumpApp(WidgetTester tester, {bool disguised = false}) async {
    transfer = FakeMediaTransfer(repo);
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(repo),
        proStoreProvider.overrideWithValue(DemoStore.pro()),
        mediaTransferProvider.overrideWithValue(transfer),
        biometricUnlockProvider.overrideWithValue(
          FakeBiometrics(availabilityValue: BiometricAvailability.unavailable),
        ),
        confirmPositionsProvider.overrideWithValue((_) => [1, 8, 23]),
        disguisedProvider.overrideWithValue(disguised),
      ],
    );
    addTearDown(container.dispose);
    transfer.autoLockSuspended = () =>
        container.read(vaultControllerProvider.notifier).autoLockSuspended;
    await tester.pumpWidget(
      UncontrolledProviderScope(container: container, child: const VaultApp()),
    );
    await tester.pumpAndSettle();
  }

  Future<void> enter(WidgetTester tester, String key, String text) =>
      tester.enterText(find.byKey(Key(key)), text);

  Future<void> tapVisible(WidgetTester tester, Finder finder) async {
    await tester.scrollUntilVisible(
      finder,
      100,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> unlock(WidgetTester tester) async {
    await enter(tester, 'passphrase', 'correct horse');
    await tester.tap(find.text('Unlock'));
    await tester.pumpAndSettle();
  }

  group('fresh install', () {
    setUp(() {
      repo = FakeVaultRepository(hasVault: false, thumbnail: tinyPng);
    });

    testWidgets('creates a vault, shows the phrase, imports and views a photo',
        (
      tester,
    ) async {
      await pumpApp(tester);
      for (final next in ['Next', 'Next', 'Get started']) {
        await tester.tap(find.text(next));
        await tester.pumpAndSettle();
      }
      expect(find.text('Create your vault'), findsOneWidget);
      await enter(tester, 'passphrase', '839201');
      await enter(tester, 'confirm', '839201');
      await tapVisible(tester, find.text('Create vault'));
      expect(repo.passphrase, '839201');

      expect(find.text('1. word1'), findsOneWidget);
      expect(find.text('24. word24'), findsOneWidget);
      await tapVisible(tester, find.text("I've written them down"));
      await enter(tester, 'word0', 'word2');
      await enter(tester, 'word1', 'word9');
      await enter(tester, 'word2', 'word24');
      await tapVisible(tester, find.text('Continue'));
      await tapVisible(tester, find.text('Open my vault'));
      expect(container.read(setupProvider), isNull);

      // Home, then the empty grid.
      await tester.tap(find.text('Photos & videos'));
      await tester.pumpAndSettle();
      expect(find.text('No photos or videos yet'), findsOneWidget);

      // Import, with auto-lock suspended only while the picker is open.
      transfer.phone = [PhoneItem('beach.png', inGallery: false)];
      await tester.tap(find.text('Import'));
      await tester.pumpAndSettle();
      expect(transfer.suspendedWhileAway, [true]);
      expect(
        container.read(vaultControllerProvider.notifier).autoLockSuspended,
        isFalse,
      );
      expect(repo.importedNames, ['beach.png']);
      expect(find.text('1 item imported'), findsOneWidget);
      expect(find.byType(Image), findsOneWidget);
      expect(find.text('No photos or videos yet'), findsNothing);

      // Viewer.
      await tester.tap(find.byType(Image));
      await tester.pumpAndSettle();
      expect(find.byKey(const Key('photo')), findsOneWidget);
    });
  });

  group('existing vault', () {
    setUp(() => repo = FakeVaultRepository(thumbnail: tinyPng));

    for (final slept in [false, true]) {
      testWidgets(
          'a pick that took too long is dropped'
          '${slept ? ', also if the phone slept' : ''}', (tester) async {
        await pumpApp(tester);
        await unlock(tester);
        await tester.tap(find.text('Photos & videos'));
        await tester.pumpAndSettle();
        final controller = container.read(vaultControllerProvider.notifier);
        var time = DateTime(2026);
        controller.now = () => time;
        transfer
          ..phone = [PhoneItem('beach.png')]
          ..pickerGate = Completer();
        await tester.tap(find.text('Import'));
        await tester.pump();
        [
          AppLifecycleState.inactive,
          AppLifecycleState.hidden,
          AppLifecycleState.paused,
        ].forEach(tester.binding.handleAppLifecycleStateChanged);
        if (slept) {
          time = time.add(kAwayLimit);
        } else {
          await tester.pump(kAwayLimit);
        }

        // Android delivers the answer before the app is shown again.
        transfer.pickerGate!.complete();
        await tester.idle();
        [
          AppLifecycleState.hidden,
          AppLifecycleState.inactive,
          AppLifecycleState.resumed,
        ].forEach(tester.binding.handleAppLifecycleStateChanged);
        await tester.pumpAndSettle();
        expect(find.text('Vault locked'), findsOneWidget);
        expect(find.text('Importing'), findsNothing);
        expect(find.byType(SnackBar), findsNothing);
        expect(repo.importedNames, isEmpty);

        // Everything works again after unlocking.
        transfer.pickerGate = null;
        await unlock(tester);
        await tester.tap(find.text('Photos & videos'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Import'));
        await tester.pumpAndSettle();
        expect(repo.importedNames, ['beach.png']);
      });
    }

    group('disguised', () {
      Future<void> openPhotos(WidgetTester tester) async {
        await pumpApp(tester, disguised: true);
        await container
            .read(vaultControllerProvider.notifier)
            .unlock('correct horse');
        await tester.pumpAndSettle();
        await tester.tap(find.text('Photos & videos'));
        await tester.pumpAndSettle();
        transfer.phone = [PhoneItem('beach.png')];
      }

      testWidgets('a picker left open ends on the calculator', (tester) async {
        await openPhotos(tester);
        transfer.pickerGate = Completer();
        await tester.tap(find.text('Import'));
        await tester.pump();
        await tester.pump(kAwayLimit);
        transfer.pickerGate!.complete();
        await tester.pumpAndSettle();
        expect(find.byType(CalculatorScreen), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
        expect(repo.importedNames, isEmpty);
      });

      for (final slept in [false, true]) {
        testWidgets(
            'a late answer to deleting originals says nothing'
            '${slept ? ', also if the phone slept' : ''}', (tester) async {
          await openPhotos(tester);
          var time = DateTime(2026);
          container.read(vaultControllerProvider.notifier).now = () => time;
          await tester.tap(find.text('Import'));
          await tester.pumpAndSettle();
          transfer.deleteGate = Completer();
          await tester.tap(find.text('Delete original'));
          await tester.pumpAndSettle();
          if (slept) {
            time = time.add(kAwayLimit);
          } else {
            await tester.pump(kAwayLimit);
          }
          transfer.deleteGate!.complete();
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          expect(transfer.deletedOriginals, ['beach.png']);
          expect(find.byType(CalculatorScreen), findsOneWidget);
          expect(find.byType(SnackBar), findsNothing);
        });
      }

      testWidgets('locking takes down a message', (tester) async {
        await openPhotos(tester);
        transfer.phone = [PhoneItem('beach.png', inGallery: false)];
        await tester.tap(find.text('Import'));
        await tester.pumpAndSettle();
        expect(find.text('1 item imported'), findsOneWidget);
        await tester.tap(find.byTooltip('Lock vault'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        expect(find.byType(CalculatorScreen), findsOneWidget);
        expect(find.byType(SnackBar), findsNothing);
      });
    });

    testWidgets('wrong passphrase stays locked, right one unlocks', (
      tester,
    ) async {
      await pumpApp(tester);
      expect(find.text('Vault locked'), findsOneWidget);

      await enter(tester, 'passphrase', 'wrong horse');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);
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
      transfer.phone = [PhoneItem('a.png', inGallery: false)];
      await tester.tap(find.text('Photos & videos'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Import'));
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
        transfer.phone = [
          for (var i = 0; i < count; i++) PhoneItem('$i.png', inGallery: false),
        ];
        await tester.tap(find.text('Import'));
        await tester.pumpAndSettle();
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
        expect(find.text('Photos & videos'), findsOneWidget);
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
        expect(find.text('Photos & videos'), findsOneWidget);

        await tester.longPress(tile(0));
        await tester.pumpAndSettle();
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(find.text('Photos & videos'), findsOneWidget);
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
