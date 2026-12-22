import 'dart:io';
import 'dart:typed_data';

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
}
