import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/features/media/media_transfer.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Export through the real Kotlin and JNI code, which the widget tests
/// replace with a fake. Leaves two tiny files in the device's Pictures and
/// Download folders.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'exports through Android, and fails cleanly when locked',
    (_) async {
      await RustLib.init();
      final root = await Directory.systemTemp.createTemp('vault_export');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('export test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      final transfer = PlatformMediaTransfer();
      expect(await transfer.prepareExport(), isTrue);
      late VaultItem item;
      for (final (name, kind) in [
        ('export test.png', ItemKind.photo),
        ('export test.pdf', ItemKind.file),
      ]) {
        item = await repository.importBytes(
          Uint8List.fromList(List.filled(100000, 7)),
          ImportOptions(name: name, kind: kind, createdAt: 1700000000),
        );
        await transfer.export(item); // must not throw
      }

      await repository.lock();
      await expectLater(
        transfer.export(item),
        throwsA(
          isA<TransferException>().having(
            (e) => e.reason,
            'reason',
            TransferFailure.locked,
          ),
        ),
      );
    },
    // Before Android 10 it asks for a folder, which a test can't answer.
    skip: !Platform.isAndroid,
  );

  testWidgets(
    'exports a photo through iOS, and fails cleanly when locked',
    (_) async {
      await RustLib.init();
      final root = await Directory.systemTemp.createTemp('vault_export');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('export test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      final transfer = PlatformMediaTransfer();
      expect(await transfer.prepareExport(), isTrue);
      // The library refuses what isn't a picture.
      final item = await repository.importBytes(
        await _png(),
        const ImportOptions(
          name: 'export test.png',
          kind: ItemKind.photo,
          createdAt: 1700000000,
        ),
      );
      await transfer.export(item); // must not throw

      await repository.lock();
      await expectLater(
        transfer.export(item),
        throwsA(
          isA<TransferException>().having(
            (e) => e.reason,
            'reason',
            TransferFailure.locked,
          ),
        ),
      );
    },
    // Needs the permission to add to the library:
    // xcrun simctl privacy booted grant photos-add uk.co.emergys.vaultnest
    skip: !Platform.isIOS,
  );
}

Future<Uint8List> _png() async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xFF3F51B5), ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(64, 48);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}
