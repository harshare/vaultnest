import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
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

const _passphrase = 'integration test passphrase';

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
    expect(find.text('Create your vault'), findsOneWidget);

    await tester.enterText(find.byKey(const Key('passphrase')), _passphrase);
    await tester.enterText(find.byKey(const Key('confirm')), _passphrase);
    await tester.tap(find.text('Create vault'));
    await _settle(tester);

    expect(find.text('Recovery phrase'), findsOneWidget);
    // The words are random; long ones can push the checkbox off screen.
    final checkbox = find.byType(Checkbox);
    await tester.scrollUntilVisible(checkbox, 100);
    await tester.tap(checkbox);
    await tester.pump();
    final continueButton = find.text('Continue');
    await tester.scrollUntilVisible(continueButton, 100);
    await tester.tap(continueButton);
    await _settle(tester);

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
  });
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
