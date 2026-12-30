import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/load_rust.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Backup and restore on iOS: the real Swift and Rust code, with a stand-in
/// for Google Drive that only debug builds have (`FakeDrive.swift`).
///
/// It uses the app's own vault directory, as uploads do, and deletes it. So it
/// refuses to run where there is a vault.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a backup comes back on a wiped phone, byte for byte',
    (tester) async {
      await loadRust();
      final support = await getApplicationSupportDirectory();
      final root = Directory('${support.path}/vaultnest');
      final vaults = Directory('${root.path}/vaults');
      expect(
        vaults.existsSync() && vaults.listSync().isNotEmpty,
        isFalse,
        reason: 'there is a vault here',
      );
      addTearDown(() => root.delete(recursive: true));

      const channel = MethodChannel('vaultberry/backup');
      final service = PlatformBackupService();
      await channel.invokeMethod<void>('useStandIn');
      Future<List<Object?>> stored() async =>
          await channel.invokeMethod<List<Object?>>('storedInStandIn') ?? [];
      Uint8List secret() => Uint8List.fromList('backup test'.codeUnits);

      final repository = await BridgeVaultRepository.open(root: root);
      final words = (await repository.createVault(secret())).recoveryWords;
      await repository.unlock(secret());
      // The large one goes up in pieces.
      final random = Random(1);
      final contents = [
        for (final size in [0, 5000, 9 << 20])
          Uint8List.fromList(List.generate(size, (_) => random.nextInt(256))),
      ];
      final ids = [
        for (final (i, content) in contents.indexed)
          // A copy, because it is zeroed.
          (await repository.importBytes(
            Uint8List.fromList(content),
            ImportOptions(
              name: 'file$i.bin',
              kind: ItemKind.file,
              createdAt: 1700000000,
            ),
          ))
              .id,
      ];

      expect(await service.isAvailable(), isTrue);
      expect(await service.signIn(), isTrue);
      await repository.enableBackup(wifiOnly: false);
      await repository.lock();
      expect(await stored(), isEmpty);
      final done = service.uploads.firstWhere((at) => at == null);
      await service.schedule(now: true);
      await done.timeout(const Duration(minutes: 1));
      expect(await stored(), hasLength(greaterThan(contents.length)));
      for (final name in await stored()) {
        expect('$name'.contains('file'), isFalse);
      }

      // A new phone.
      root
        ..deleteSync(recursive: true)
        ..createSync();
      final restored = await BridgeVaultRepository.open(root: root);
      await service.fetchBackups();
      await restored.openBackupWithRecoveryPhrase(words);
      var progress = 0.0;
      expect(
        await service.downloadBackup(onProgress: (at) => progress = at),
        0,
      );
      expect(progress, 1);
      await restored.finishRestore(withoutDamaged: false);
      for (final (i, id) in ids.indexed) {
        expect(
          listEquals(await restored.readBytes(id), contents[i]),
          isTrue,
          reason: 'file $i',
        );
      }

      // Turned off: nothing stays in the storage.
      await restored.disableBackup();
      final deleted = service.uploads.firstWhere((at) => at == null);
      await service.schedule();
      await deleted.timeout(const Duration(minutes: 1));
      expect(await stored(), isEmpty);
      await expectLater(
        service.fetchBackups(),
        throwsA(
          isA<BackupException>()
              .having((e) => e.reason, 'reason', BackupFailure.notFound),
        ),
      );
      await restored.lock();
    },
    skip: !Platform.isIOS,
    timeout: const Timeout(Duration(minutes: 5)),
  );
}
