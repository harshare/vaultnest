import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/app.dart';
import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/features/vault/vault_repository.dart';
import 'package:vault/src/rust/api/vault.dart' as bridge;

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

/// Checks that run against the real Rust vault through the bridge. Shared by
/// `integration_test/vault_test.dart` (on a device or emulator) and
/// `test/bridge_host_test.dart` (on the host, with a host build of
/// `vault_bridge`). `RustLib.init` must already have run.
void vaultChecks() {
  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('vault_test_');
  });

  tearDown(() async {
    bridge.lock();
    await root.delete(recursive: true);
  });

  test('create, import, lock, unlock and read back', () async {
    final repo = BridgeVaultRepository(rootDir: () async => root.path);
    await repo.open();
    expect(await repo.vaultCount(), 0);

    final words = await repo.createVault(_passphrase);
    expect(words, hasLength(24));
    expect(repo.isUnlocked(), isTrue);

    final id = await repo.importPhoto(name: 'test.png', bytes: testPng);
    final photos = await repo.listPhotos();
    expect(photos.map((p) => p.id), [id]);
    expect(photos.single.hasThumbnail, isTrue);

    repo.lock();
    expect(repo.isUnlocked(), isFalse);
    await expectLater(repo.listPhotos(), throwsA(VaultError.locked));
    await expectLater(repo.readItem(id), throwsA(VaultError.locked));
    await expectLater(
      repo.unlock('wrong passphrase'),
      throwsA(VaultError.wrongPassphrase),
    );
    expect(repo.isUnlocked(), isFalse);

    await repo.unlock(_passphrase);
    expect(await repo.readItem(id), testPng);
    final thumbnail = await repo.readThumbnail(id);
    expect(thumbnail!.sublist(0, 3), [0xFF, 0xD8, 0xFF], reason: 'JPEG');

    // Nothing on disk holds the name or the image in the clear.
    final pngMagic = testPng.sublist(0, 8);
    await for (final entity in root.list(recursive: true)) {
      if (entity is! File) continue;
      expect(entity.path, isNot(contains('test.png')));
      final bytes = await entity.readAsBytes();
      expect(_contains(bytes, pngMagic), isFalse);
      expect(_contains(bytes, 'test.png'.codeUnits), isFalse);
    }
  });

  testWidgets('app creates a vault, imports a photo and shows it', (
    tester,
  ) async {
    final picker = _OnePhotoPicker(
      PickedPhoto(name: 'test.png', bytes: Uint8List.fromList(testPng)),
    );
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          vaultRepositoryProvider.overrideWithValue(
            BridgeVaultRepository(rootDir: () async => root.path),
          ),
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
    await tester.tap(find.byType(Checkbox));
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

    await tester.tap(find.byTooltip('Lock vault'));
    await _settle(tester);
    expect(find.text('Vault locked'), findsOneWidget);
    expect(bridge.isUnlocked(), isFalse);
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

bool _contains(List<int> haystack, List<int> needle) {
  outer:
  for (var i = 0; i + needle.length <= haystack.length; i++) {
    for (var j = 0; j < needle.length; j++) {
      if (haystack[i + j] != needle[j]) continue outer;
    }
    return true;
  }
  return false;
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
