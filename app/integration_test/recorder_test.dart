import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/load_rust.dart';
import 'package:vault/src/vault/vault_repository.dart';

import 'plaintext_files.dart';

/// The iPhone's video recorder (`VideoRecorder.swift`) with made-up pictures
/// and sound, since the simulator has no camera: the real encoders, the real
/// Rust code and the real player.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'a video goes into the vault while it is made',
    (tester) async {
      await loadRust();
      final support = await getApplicationSupportDirectory();
      final root = await support.createTemp('recorder_test');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('recorder test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      const channel = MethodChannel('vaultberry/camera');
      final sandbox = support.parent.parent;
      Future<String?> record() => channel.invokeMethod('recordTestPattern');

      final recording = record();
      await Future<void>.delayed(const Duration(seconds: 2));
      expect(plaintextFiles(sandbox), isEmpty);
      final id = await recording;
      expect(plaintextFiles(sandbox), isEmpty);

      final item = (await repository.list(kind: ItemKind.video)).single;
      expect(item.id, id);
      final mp4 = await repository.readBytes(id!);
      expect(String.fromCharCodes(mp4.sublist(4, 8)), 'ftyp');
      expect(String.fromCharCodes(mp4), contains('+51.5007-000.1246/'));
      expect(await repository.readThumbnail(id), isNotNull);

      // iOS's own player accepts it. It was recorded sideways.
      final player = await PlatformVaultPlayer().open(item);
      expect(player.duration.inMilliseconds, inInclusiveRange(2800, 3200));
      expect(player.aspectRatio, closeTo(9 / 16, 0.01));
      await player.close();

      // Locked meanwhile: nothing is kept.
      final broken = record();
      final failed = expectLater(
        broken,
        throwsA(
          isA<PlatformException>().having((e) => e.code, 'code', 'locked'),
        ),
      );
      await Future<void>.delayed(const Duration(seconds: 1));
      await repository.lock();
      await failed;
      await repository.unlock(secret());
      expect(await repository.list(kind: ItemKind.video), hasLength(1));
      expect(plaintextFiles(sandbox), isEmpty);
    },
    skip: !Platform.isIOS,
  );
}
