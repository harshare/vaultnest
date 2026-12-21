import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// The in-vault camera through the real Kotlin, CameraX and Rust code: what
/// it captures is in the vault, and nowhere else.
///
/// Needs a device or emulator with a camera, on Android 10 or newer. Tap
/// "Allow" when Android asks for the camera and the microphone.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets(
    'photos and videos are only ever in the vault',
    (tester) async {
      await RustLib.init();
      final support = await getApplicationSupportDirectory();
      final root = await support.createTemp('camera_test');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('camera test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      final camera = PlatformVaultCamera();
      expect(await camera.request(CameraPermission.camera), isTrue);
      await camera.request(CameraPermission.microphone);
      final view = ValueNotifier<CameraView?>(null);
      await tester.pumpWidget(
        ValueListenableBuilder(
          valueListenable: view,
          builder: (context, view, _) => view == null
              ? const SizedBox.shrink()
              : Texture(textureId: view.textureId),
        ),
      );
      Future<void> open({required bool video}) => camera.open(
            front: false,
            video: video,
            keepLocation: false,
            onView: (v) => view.value = v,
            onFailed: () => fail('the camera stopped'),
          );

      // The app's whole private directory, which holds its caches too.
      final sandbox = support.parent;
      final shared = await camera.sharedMediaCount();
      expect(shared, isNotNull);

      await open(video: false);
      await Future<void>.delayed(const Duration(seconds: 2));
      final photo = await camera.takePhoto(Flash.off);
      final jpeg = await repository.readBytes(photo);
      expect(jpeg.sublist(0, 2), [0xFF, 0xD8]);
      expect(await repository.readThumbnail(photo), isNotNull);
      expect(await camera.sharedMediaCount(), shared);
      expect(_plaintextFiles(sandbox), isEmpty);

      await open(video: true);
      await Future<void>.delayed(const Duration(seconds: 1));
      final recording = camera.record(onStarted: () {});
      await Future<void>.delayed(const Duration(seconds: 2));
      // Also while it is being made.
      expect(_plaintextFiles(sandbox), isEmpty);
      await Future<void>.delayed(const Duration(seconds: 1));
      await camera.stopRecording();
      final video = await recording;
      final mp4 = await repository.readBytes(video);
      expect(String.fromCharCodes(mp4.sublist(4, 8)), 'ftyp');
      expect(await repository.readThumbnail(video), isNotNull);
      expect(await camera.sharedMediaCount(), shared);
      expect(_plaintextFiles(sandbox), isEmpty);

      // Android's own player accepts it, and knows how long it is.
      final item = (await repository.list(kind: ItemKind.video)).single;
      final player = await PlatformVaultPlayer().open(item);
      expect(player.duration, greaterThan(const Duration(seconds: 1)));
      await player.close();

      // Nothing is saved, or left behind, once the vault is locked.
      await open(video: false);
      await repository.lock();
      await expectLater(
        camera.takePhoto(Flash.off),
        throwsA(
          isA<CameraException>()
              .having((e) => e.reason, 'reason', CameraFailure.locked),
        ),
      );
      expect(await camera.sharedMediaCount(), shared);
      expect(_plaintextFiles(sandbox), isEmpty);
      await camera.close();
      binding.framePolicy =
          LiveTestWidgetsFlutterBindingFramePolicy.fadePointers;
    },
    skip: !Platform.isAndroid,
  );
}

/// Files under [dir] that start like a JPEG or an MP4, or are the file that
/// CameraX's recorder is told about but must never get.
List<String> _plaintextFiles(Directory dir) {
  final found = <String>[];
  for (final file in dir.listSync(recursive: true, followLinks: false)) {
    if (file is! File) continue;
    if (file.path.endsWith('/unused')) found.add('recorder output');
    final RandomAccessFile open;
    try {
      open = file.openSync();
    } on FileSystemException {
      continue; // gone again
    }
    final start = open.readSync(12);
    open.closeSync();
    final jpeg = start.length > 2 &&
        start[0] == 0xFF &&
        start[1] == 0xD8 &&
        start[2] == 0xFF;
    final mp4 =
        start.length > 8 && String.fromCharCodes(start.sublist(4, 8)) == 'ftyp';
    if (jpeg) found.add('JPEG');
    if (mp4) found.add('MP4');
  }
  return found;
}
