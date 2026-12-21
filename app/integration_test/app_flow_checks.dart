import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// A valid 2x2 PNG. The core decodes it to make a thumbnail.
final Uint8List testPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x02, 0x00, 0x00, 0x00, 0x02,
  0x08, 0x02, 0x00, 0x00, 0x00, 0xFD, 0xD4, 0x9A, 0x73, 0x00, 0x00, 0x00,
  0x10, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0xF8, 0xCF, 0xC0, 0x00,
  0x44, 0x0C, 0x10, 0x0A, 0x00, 0x1F, 0xEE, 0x03, 0xFD, 0x8B, 0x5F, 0x14,
  0xD4, 0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60,
  0x82,
]);

const _pin = '839201';
const _newPin = '471082';
const _newPattern = [1, 6, 5, 2, 8, 4, 0];

/// The whole app against the real Rust vault: create, recovery phrase,
/// import, grid, viewer, delete, lock. Shared by `integration_test/app_flow_test.dart`
/// (on a device or emulator) and `test/bridge_host_test.dart` (on the host,
/// with a host build of `vault_bridge`). `RustLib.init` must already have
/// run.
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
        playbackDir: Directory('${root.path}/playback'),
      ),
    ))!;
    addTearDown(() => tester.runAsync(repository.lock));
    final picker = _OnePhotoPicker(
      PickedPhoto(name: 'test.png', bytes: Uint8List.fromList(testPng)),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(repository),
          photoPickerProvider.overrideWithValue(picker),
        ],
        child: const VaultApp(),
      ),
    );
    await _settle(tester);
    for (final next in ['Next', 'Next', 'Get started']) {
      await tester.tap(find.text(next));
      await _settle(tester);
    }
    expect(find.text('Create your vault'), findsOneWidget);

    // The real strength check refuses an obvious PIN.
    await _enter(tester, 'passphrase', '123456');
    await _tap(tester, find.text('Create vault'));
    expect(find.textContaining('easy to guess.'), findsOneWidget);

    await _enter(tester, 'passphrase', _pin);
    await _enter(tester, 'confirm', _pin);
    await _tap(tester, find.text('Create vault'));

    expect(find.text('Recovery phrase'), findsOneWidget);
    final words = [
      for (final chip in tester.widgetList<Chip>(find.byType(Chip)))
        (chip.label as Text).data!.split(' ').last,
    ];
    expect(words.length, 24);
    await _tap(tester, find.text("I've written them down"));
    for (var i = 0; i < 3; i++) {
      final field = tester.widget<SecretTextField>(find.byKey(Key('word$i')));
      final number = int.parse(field.label.split(' ').last);
      await _enter(tester, 'word$i', words[number - 1]);
    }
    await _tap(tester, find.text('Continue'));
    if (find.text('Not now').evaluate().isNotEmpty) {
      await _tap(tester, find.text('Not now')); // biometrics, on a device
    }
    await _tap(tester, find.text('Open my vault'));

    await tester.tap(find.text('Photos & videos'));
    await _settle(tester);
    expect(find.text('No photos yet'), findsOneWidget);

    await tester.tap(find.text('Import photo'));
    await _settle(tester);
    expect(find.byType(Image), findsOneWidget, reason: 'thumbnail tile');

    await tester.tap(find.byType(Image));
    await _settle(tester);
    expect(find.byKey(const Key('photo')), findsOneWidget);

    await tester.tap(find.byTooltip('Delete photo'));
    await _settle(tester);
    await tester.tap(find.text('Delete'));
    await _settle(tester);
    expect(find.text('Photo deleted'), findsOneWidget);
    expect(find.text('No photos yet'), findsOneWidget);
    expect(await tester.runAsync(repository.list), isEmpty);

    await tester.tap(find.byTooltip('Lock vault'));
    await _settle(tester);
    expect(find.text('Vault locked'), findsOneWidget);
    expect(repository.isUnlocked, isFalse);

    // Wrong PINs, until the real delay starts.
    for (var i = 0; i < 5; i++) {
      await _enter(tester, 'passphrase', '000000');
      await _tap(tester, find.text('Unlock'));
    }
    expect(find.textContaining('Try again in 0:'), findsOneWidget);

    // Forgot PIN: the recovery phrase still works and sets a new PIN.
    await _tap(tester, find.text('Forgot your PIN, pattern or passphrase?'));
    await _enter(tester, 'recovery', words.join(' '));
    await _tap(tester, find.text('Unlock'));
    expect(
      find.text('Choose a new PIN, pattern or passphrase'),
      findsOneWidget,
    );
    await _tap(tester, find.text('Pattern'));
    await _draw(tester, _newPattern);
    await _draw(tester, _newPattern);
    await _tap(tester, find.text('Save'));
    expect(find.text('5 wrong unlock attempts'), findsOneWidget);

    await tester.tap(find.byTooltip('Lock vault'));
    await _settle(tester);
    await _draw(tester, _newPattern);
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(find.textContaining('wrong unlock attempt'), findsNothing);

    // Change it inside the app: Rust checks the current one first.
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

class _OnePhotoPicker implements PhotoPicker {
  _OnePhotoPicker(this.photo);

  PickedPhoto? photo;

  @override
  Future<PickedPhoto?> pickPhoto() async {
    final picked = photo;
    photo = null;
    return picked;
  }
}
