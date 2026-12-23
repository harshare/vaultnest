import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/features/camera/vault_camera.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/vault/vault_repository.dart';

import 'plaintext_files.dart';

/// Scanning through the real Kotlin, CameraX and Rust code: a page from the
/// camera becomes an encrypted document, and its text is read on the phone.
///
/// Needs a device or emulator with a camera, on Android 10 or newer. Tap
/// "Allow" when Android asks for the camera.
void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets(
    'a scanned page is only ever in the vault',
    (tester) async {
      await RustLib.init();
      final support = await getApplicationSupportDirectory();
      final root = await support.createTemp('scanner_test');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('scanner test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      final camera = PlatformVaultCamera();
      expect(await camera.request(CameraPermission.camera), isTrue);
      final view = ValueNotifier<CameraView?>(null);
      await tester.pumpWidget(
        ValueListenableBuilder(
          valueListenable: view,
          builder: (context, view, _) => view == null
              ? const SizedBox.shrink()
              : Texture(textureId: view.textureId),
        ),
      );
      final sandbox = support.parent;
      final shared = await camera.sharedMediaCount();
      await camera.open(
        front: false,
        video: false,
        keepLocation: false,
        onView: (v) => view.value = v,
        onFailed: () => fail('the camera stopped'),
      );
      await Future<void>.delayed(const Duration(seconds: 2));

      final page = await camera.scanPage(Flash.off);
      final scanned = repository.scanPages().single;
      expect(scanned.id, page);
      expect(scanned.corners, hasLength(8));
      expect((await repository.scanPhoto(page)).sublist(0, 2), [0xFF, 0xD8]);
      expect(plaintextFiles(sandbox), isEmpty);

      final item = await repository.saveScan(
        'Scan',
        const DocumentDetails(docType: 'other'),
      );
      expect(repository.scanPages(), isEmpty);
      final pdf = await repository.readBytes(item.id);
      expect(String.fromCharCodes(pdf.sublist(0, 5)), '%PDF-');
      expect(await repository.readThumbnail(item.id), isNotNull);

      final clock = Stopwatch()..start();
      expect(await repository.readNextText(), item.id);
      // A duration says nothing about the page.
      debugPrint('Reading a page took ${clock.elapsedMilliseconds} ms');
      expect(await repository.readNextText(), isNull);
      expect(await camera.sharedMediaCount(), shared);
      expect(plaintextFiles(sandbox), isEmpty);

      // Locking wipes a scan that wasn't saved, and takes no more pages.
      await camera.scanPage(Flash.off);
      await repository.lock();
      expect(repository.scanPages(), isEmpty);
      await expectLater(
        camera.scanPage(Flash.off),
        throwsA(
          isA<CameraException>()
              .having((e) => e.reason, 'reason', CameraFailure.locked),
        ),
      );
      expect(repository.scanPages(), isEmpty);
      await camera.close();
      binding.framePolicy =
          LiveTestWidgetsFlutterBindingFramePolicy.fadePointers;
    },
    skip: !Platform.isAndroid,
  );
}
