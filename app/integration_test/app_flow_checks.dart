import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/disguise/calculator_screen.dart';
import 'package:vault/src/features/disguise/disguise.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

import '../test/fake_backup_service.dart';
import '../test/fake_media.dart';

const _pin = '839201';
const _newPin = '471082';
const _newPattern = [1, 5, 6, 12, 11, 16, 17];

/// The whole app against the real Rust vault: create, recovery phrase,
/// import, delete originals, album, viewer, delete, lock, backup settings.
/// Shared by `integration_test/app_flow_test.dart` (on a device or emulator)
/// and `test/bridge_host_test.dart` (on the host, with a host build of
/// `vault_bridge`). `RustLib.init` must already have run.
void appFlowChecks() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vault_test_');
  });

  tearDown(() async {
    await root.delete(recursive: true);
  });

  testWidgets('app creates a vault, imports a photo, shows and deletes it', (
    tester,
  ) async {
    // On a device, the real keyboard would also be connected to the fields and
    // can overwrite what `enterText` puts in them.
    final textInput = tester.testTextInput;
    if (!textInput.isRegistered) {
      textInput.register();
      addTearDown(textInput.unregister);
    }

    // Real Rust calls need real async, outside the test's fake clock.
    final repository = (await tester.runAsync(
      () => BridgeVaultRepository.open(
        root: Directory('${root.path}/vaults'),
      ),
    ))!;
    addTearDown(() => tester.runAsync(repository.lock));
    final transfer = FakeMediaTransfer(repository)
      ..phone = [
        PhoneItem('one.png'),
        PhoneItem('broken.png', readable: false),
        PhoneItem('two.png'),
      ];
    final backup = FakeBackupService();
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
          proStoreProvider.overrideWithValue(DemoStore.pro()),
          mediaTransferProvider.overrideWithValue(transfer),
          backupServiceProvider.overrideWithValue(backup),
        ],
        child: const VaultApp(),
      ),
    );
    await _settle(tester);
    for (final next in ['Next', 'Next', 'Get started']) {
      await tester.tap(find.text(next));
      await _settle(tester);
    }
    await _waitFor(tester, find.text('Create your vault'));

    // The real strength check refuses an obvious PIN.
    await _enter(tester, 'passphrase', '123456');
    await _tap(tester, find.text('Create vault'));
    await _waitFor(tester, find.textContaining('easy to guess.'));

    await _enter(tester, 'passphrase', _pin);
    await _enter(tester, 'confirm', _pin);
    await _tap(tester, find.text('Create vault'));

    await _waitFor(tester, find.text('Recovery phrase'));
    final words = [
      for (final text in tester.widgetList<Text>(
        find.textContaining(RegExp(r'^\d+\. ')),
      ))
        text.data!.split(' ').last,
    ];
    expect(words.length, 24);
    await _tap(tester, find.text("I've written them down"));
    await _enter(tester, 'recovery', words.join(' '));
    await _tap(tester, find.text('Continue'));
    // Saved without a spinner, so a slow disk can outlast `_settle`.
    await _waitFor(tester, find.text('Not now'));
    // Biometrics come first on a device that has them.
    if (find.text('Encrypted backup').evaluate().isEmpty) {
      await _tap(tester, find.text('Not now'));
    }
    await _waitFor(tester, find.text('Encrypted backup'));
    await _waitFor(tester, find.text('Not now'));
    await _tap(tester, find.text('Not now')); // backup

    await tester.tap(find.text('Photos & videos'));
    await _settle(tester);
    await _waitFor(tester, find.text('No photos or videos yet'));

    await tester.tap(find.text('Import'));
    await _settle(tester);
    await _waitFor(tester, find.text("1 of 3 items couldn't be imported."));
    // The originals go only after the real vault has read both copies back.
    await tester.tap(find.text('Delete originals'));
    await _settle(tester);
    await _waitFor(tester, find.text('Originals deleted'));
    expect(transfer.deletedOriginals, ['one.png', 'two.png']);
    expect(find.byType(Image), findsNWidgets(2), reason: 'thumbnail tiles');

    // Into a new album, and shown from there.
    await tester.longPress(find.byType(Image).first);
    await _settle(tester);
    await tester.tap(find.byTooltip('Move selected'));
    await _settle(tester);
    await tester.tap(find.text('New album'));
    await _settle(tester);
    await tester.enterText(find.byKey(const Key('album-name')), 'Summer');
    await tester.tap(find.text('Create'));
    await _settle(tester);
    await _waitFor(tester, find.text('1 photo moved'));
    await tester.binding.handlePopRoute();
    await _settle(tester);
    await tester.tap(find.text('Albums & files'));
    await _settle(tester);
    await _waitFor(tester, find.text('Summer'));
    await tester.tap(find.text('Summer'));
    await _settle(tester);
    await _waitFor(tester, find.byType(Image));

    await tester.tap(find.byType(Image));
    await _settle(tester);
    await _waitFor(tester, find.byKey(const Key('photo')));

    await tester.tap(find.byTooltip('Delete photo'));
    await _settle(tester);
    await tester.tap(find.text('Delete'));
    await _settle(tester);
    await _waitFor(tester, find.text('Photo deleted'));
    await _waitFor(tester, find.text('No photos or videos yet'));
    expect(await tester.runAsync(repository.list), hasLength(1));

    await tester.tap(find.byTooltip('Lock vault'));
    await _settle(tester);
    await _waitFor(tester, find.text('Vault locked'));
    expect(repository.isUnlocked, isFalse);

    // Wrong PINs, until the real delay starts.
    for (var i = 0; i < 5; i++) {
      await _enter(tester, 'passphrase', '000000');
      await _tap(tester, find.text('Unlock'));
    }
    await _waitFor(tester, find.textContaining('Try again in 0:'));

    // Forgot PIN: the recovery phrase still works and sets a new PIN.
    await _tap(tester, find.text('Forgot your PIN, pattern or passphrase?'));
    // The real list names a word that isn't on it.
    await _enter(
      tester,
      'recovery',
      [...words.take(4), 'aple', ...words.skip(5)].join(' '),
    );
    await _tap(tester, find.text('Unlock'));
    await _waitFor(tester, find.textContaining('Word 5 ("aple")'));
    // Copied with its numbers and some dots.
    await _enter(
      tester,
      'recovery',
      [for (final (i, word) in words.indexed) '${i + 1}.$word.'].join(' '),
    );
    await _tap(tester, find.text('Unlock'));
    await _waitFor(
      tester,
      find.text('Choose a new PIN, pattern or passphrase'),
    );
    await _tap(tester, find.text('Pattern'));
    await _draw(tester, _newPattern);
    await _draw(tester, _newPattern);
    await _tap(tester, find.text('Save'));
    await _waitFor(tester, find.text('5 wrong unlock attempts'));

    await tester.tap(find.byTooltip('Lock vault'));
    await _settle(tester);
    await _draw(tester, _newPattern);
    await _waitFor(tester, find.text('Photos & videos'));
    expect(find.textContaining('wrong unlock attempt'), findsNothing);

    // Change it inside the app: Rust checks the current one first.
    await _tap(tester, find.byTooltip('Menu'));
    await _tap(tester, find.text('Change PIN, pattern or passphrase'));
    await _draw(tester, _newPattern.reversed.toList());
    expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);
    await _draw(tester, _newPattern);
    await _enter(tester, 'passphrase', _newPin);
    await _enter(tester, 'confirm', _newPin);
    await _tap(tester, find.text('Save'));
    expect(find.textContaining('Changed.'), findsOneWidget);

    await tester.tap(find.byTooltip('Lock vault'));
    await _settle(tester);
    await _enter(tester, 'passphrase', _pin);
    await _tap(tester, find.text('Unlock'));
    expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);
    await _enter(tester, 'passphrase', _newPin);
    await _tap(tester, find.text('Unlock'));
    expect(find.text('Photos & videos'), findsOneWidget);

    // Backup settings are kept by the real vault, over a lock as well.
    await _tap(tester, find.byTooltip('Menu'));
    await _tap(tester, find.text('Encrypted backup'));
    await _tap(tester, find.text('Turn on backup'));
    await _waitFor(tester, find.text('Back up now'));
    await _tap(tester, find.text('Only on Wi-Fi'));
    await _waitFor(
      tester,
      find.byWidgetPredicate(
        (widget) =>
            widget is SwitchListTile &&
            !widget.value &&
            (widget.title! as Text).data == 'Only on Wi-Fi',
      ),
    );
    expect(backup.schedules.last, isFalse);
    await tester.runAsync(repository.lock);
    await tester.runAsync(
      () => repository.unlock(Uint8List.fromList(_newPin.codeUnits)),
    );
    final status = await tester.runAsync(repository.backupStatus);
    expect(status?.wifiOnly, isFalse);
    expect(status?.passphraseOpens, isFalse);
    expect(status?.lastBackup, isNull);
    expect(status?.pending, isTrue);
    await _tap(tester, find.text('Turn off and delete backup'));
    await tester.tap(find.text('Turn off and delete'));
    await _settle(tester);
    await _waitFor(tester, find.text('Turn on backup'));
  });

  testWidgets(
      'a decoy made in the app is a separate vault, also through the '
      'calculator', (tester) async {
    final textInput = tester.testTextInput;
    if (!textInput.isRegistered) {
      textInput.register();
      addTearDown(textInput.unregister);
    }
    Uint8List bytes(String secret) => Uint8List.fromList(secret.codeUnits);
    final repository = (await tester.runAsync(() async {
      final repository = await BridgeVaultRepository.open(
        root: Directory('${root.path}/vaults'),
      );
      await repository.createVault(bytes(_pin));
      await repository.unlock(bytes(_pin));
      await repository.confirmRecoveryPhrase();
      await repository.importBytes(
        bytes('secret'),
        const ImportOptions(
          name: 'secret.txt',
          kind: ItemKind.file,
          createdAt: 0,
        ),
      );
      await repository.lock();
      return repository;
    }))!;
    addTearDown(() => tester.runAsync(repository.lock));
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
          proStoreProvider.overrideWithValue(DemoStore.pro()),
          backupServiceProvider.overrideWithValue(FakeBackupService()),
          disguisedProvider.overrideWithValue(true),
        ],
        child: const VaultApp(),
      ),
    );
    await _settle(tester);

    Future<void> typePin(String pin) async {
      for (final key in ['AC', ...pin.split(''), '=']) {
        await tester.tap(find.byKey(Key('key $key')));
        await tester.pump();
      }
    }

    await typePin(_pin);
    await _waitFor(tester, find.text('Photos & videos'));
    await _tap(tester, find.byTooltip('Menu'));
    await _tap(tester, find.text('Decoy vault'));
    await _tap(tester, find.text('Set up a decoy vault'));
    await _enter(tester, 'passphrase', _pin);
    await _tap(tester, find.text('Continue'));
    await _enter(tester, 'passphrase', _newPin);
    await _enter(tester, 'confirm', _newPin);
    await _tap(tester, find.text('Create decoy vault'));
    await _waitFor(tester, find.text("Decoy's recovery phrase"));
    await _tap(tester, find.text('Done'));
    expect(await tester.runAsync(repository.hasDecoy), isTrue);

    await tester.tap(find.byTooltip('Lock vault'));
    await _waitFor(tester, find.byType(CalculatorScreen));
    await typePin(_newPin);
    await _waitFor(tester, find.text('Photos & videos'));
    expect(await tester.runAsync(repository.list), isEmpty);
    expect(await tester.runAsync(repository.hasDecoy), isFalse);

    await tester.tap(find.byTooltip('Lock vault'));
    await _waitFor(tester, find.byType(CalculatorScreen));
    await typePin(_pin);
    await _waitFor(tester, find.text('Photos & videos'));
    expect(await tester.runAsync(repository.list), hasLength(1));
    await _tap(tester, find.byTooltip('Menu'));
    await _tap(tester, find.text('Decoy vault'));
    await _tap(tester, find.text('Delete the decoy vault'));
    await tester.tap(find.text('Delete'));
    await _waitFor(tester, find.text('Set up a decoy vault'));
    expect(await tester.runAsync(repository.vaultCount), 1);
  });
}

Future<void> _enter(WidgetTester tester, String key, String text) async {
  final field = find.byKey(Key(key));
  await tester.ensureVisible(field);
  await tester.enterText(field, text);
  await tester.pump();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await tester.scrollUntilVisible(
    finder,
    100,
    scrollable: find.byType(Scrollable).first,
  );
  // It was scrolled to, but hasn't moved there yet.
  await tester.pump();
  await tester.tap(finder);
  await _settle(tester);
}

Future<void> _draw(WidgetTester tester, List<int> dots) async {
  final pad = find.byType(PatternPad);
  await tester.ensureVisible(pad);
  await tester.pump();
  final origin = tester.getTopLeft(pad);
  final gesture = await tester.startGesture(
    origin + PatternPad.centerOf(dots.first),
  );
  for (final dot in dots.skip(1)) {
    await gesture.moveTo(origin + PatternPad.centerOf(dot));
  }
  await gesture.up();
  await _settle(tester);
}

/// Pumps until the UI settles, giving real Rust calls (key derivation
/// takes a moment) wall-clock time to finish. `pumpAndSettle` alone would
/// never return while a progress spinner animates.
Future<void> _settle(WidgetTester tester) async {
  var quiet = 0;
  for (var i = 0; i < 200; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    // Long enough for route transitions to finish.
    await tester.pump(const Duration(milliseconds: 400));
    final busy = find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
    quiet = busy ? 0 : quiet + 1;
    if (quiet >= 3) return;
  }
  fail('UI did not settle');
}

/// Pumps until [finder] matches, then settles. For results of real Rust
/// calls that show no spinner, where [_settle] alone can return before a slow
/// disk is done. While one screen gives way to another, both can show the same
/// message, so it waits for that to end too.
Future<void> _waitFor(WidgetTester tester, Finder finder) async {
  for (var i = 0; i < 200 && finder.evaluate().length != 1; i++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 50)),
    );
    await tester.pump(const Duration(milliseconds: 50));
  }
  // It may still be sliding in, and a tap would miss it. While a screen
  // closes, a notice also shows on both screens.
  await _settle(tester);
  expect(finder, findsOneWidget);
}
