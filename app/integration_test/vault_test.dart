import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Draws a [width]×[height] PNG with the engine, so the test image is real.
Future<Uint8List> makePng(int width, int height) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final paint = ui.Paint()..color = const ui.Color(0xFF3F51B5);
  canvas
    ..drawRect(
      ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()),
      paint,
    )
    ..drawCircle(
      ui.Offset(width / 2, height / 2),
      height / 3,
      ui.Paint()..color = const ui.Color(0xFFFFC107),
    );
  final image = await recorder.endRecording().toImage(width, height);
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  return data!.buffer.asUint8List();
}

Uint8List utf8Bytes(String s) => Uint8List.fromList(utf8.encode(s));

Future<void> expectVaultError(Future<Object?> call, VaultError code) async {
  await expectLater(
    call,
    throwsA(isA<VaultException>().having((e) => e.code, 'code', code)),
  );
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  late Directory temp;
  late BridgeVaultRepository repository;
  late Directory playbackDir;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('vault_it');
    playbackDir = Directory('${temp.path}/playback');
    repository = await BridgeVaultRepository.open(
      root: Directory('${temp.path}/vaults'),
      playbackDir: playbackDir,
    );
  });

  tearDown(() async {
    await repository.lock();
    await temp.delete(recursive: true);
  });

  testWidgets('create, import image, lock, unlock, read back', (_) async {
    const passphrase = 'integration test passphrase';

    // Create: the passphrase bytes are zeroed after the call.
    final createBytes = utf8Bytes(passphrase);
    final created = await repository.createVault(createBytes);
    expect(createBytes.every((b) => b == 0), isTrue);
    expect(created.recoveryWords.split(' '), hasLength(24));
    expect(repository.isUnlocked, isFalse);

    // Unlock and import a real PNG.
    expect(await repository.unlock(utf8Bytes(passphrase)), created.vaultId);
    final png = await makePng(640, 480);
    final original = Uint8List.fromList(png); // importBytes zeroes its input
    final item = await repository.importBytes(
      png,
      const ImportOptions(
        name: 'Test Image.png',
        kind: ItemKind.photo,
        createdAt: 1700000000,
      ),
    );
    expect(png.every((b) => b == 0), isTrue);
    expect(item.hasThumbnail, isTrue);
    expect(item.size, original.length);

    // Lock: everything needs the vault again.
    await repository.lock();
    expect(repository.isUnlocked, isFalse);
    await expectVaultError(repository.list(), VaultError.locked);
    await expectVaultError(repository.readBytes(item.id), VaultError.locked);

    // A wrong passphrase does not open it.
    await expectVaultError(
      repository.unlock(utf8Bytes('wrong passphrase')),
      VaultError.wrongSecretOrCorrupted,
    );

    // Unlock again and read everything back.
    expect(await repository.unlock(utf8Bytes(passphrase)), created.vaultId);
    final items = await repository.list();
    expect(items.map((i) => i.id), [item.id]);
    expect(items.single.name, 'Test Image.png');
    expect(await repository.readBytes(item.id), original);

    final thumb = await repository.readThumbnail(item.id);
    expect(thumb, isNotNull);
    final codec = await ui.instantiateImageCodec(thumb!);
    final frame = (await codec.getNextFrame()).image;
    expect((frame.width, frame.height), (256, 192));

    expect((await repository.search('test')).map((i) => i.id), [item.id]);
    expect(await repository.search('nothing'), isEmpty);

    // Recovery phrase opens the same vault.
    await repository.lock();
    expect(
      await repository.unlockWithRecoveryPhrase(created.recoveryWords),
      created.vaultId,
    );
  });

  testWidgets('streamed reads arrive in chunks without touching disk', (
    _,
  ) async {
    const passphrase = 'stream test';
    await repository.createVault(utf8Bytes(passphrase));
    await repository.unlock(utf8Bytes(passphrase));
    final data = Uint8List.fromList(List.generate(300000, (i) => i % 251));
    final item = await repository.importBytes(
      Uint8List.fromList(data),
      const ImportOptions(name: 'blob.bin', kind: ItemKind.file, createdAt: 0),
    );

    final chunks = await repository.readStream(item.id).toList();
    expect(chunks.length, greaterThan(1));
    expect(chunks.every((c) => c.length <= 64 * 1024), isTrue);
    expect(chunks.expand((c) => c).toList(), data);
    expect(playbackDir.existsSync(), isFalse, reason: 'no plaintext files');
  });

  testWidgets('a truncated file fails instead of returning partial data', (
    _,
  ) async {
    const passphrase = 'truncation test';
    final created = await repository.createVault(utf8Bytes(passphrase));
    await repository.unlock(utf8Bytes(passphrase));
    final item = await repository.importBytes(
      Uint8List.fromList(List.generate(200000, (i) => i % 13)),
      const ImportOptions(name: 'long.bin', kind: ItemKind.file, createdAt: 0),
    );

    // Cut the last 1000 bytes off the (only) encrypted blob on disk.
    final blobs =
        Directory('${temp.path}/vaults/vaults/${created.vaultId}/blobs')
            .listSync()
            .whereType<File>()
            .toList();
    expect(blobs, hasLength(1));
    final sealed = await blobs.single.readAsBytes();
    await blobs.single.writeAsBytes(sealed.sublist(0, sealed.length - 1000));

    final received = <int>[];
    await expectLater(
      repository.readStream(item.id).forEach(received.addAll),
      throwsA(
        isA<VaultException>().having(
          (e) => e.code,
          'code',
          VaultError.wrongSecretOrCorrupted,
        ),
      ),
    );
    // Earlier chunks did arrive (each is authenticated), but the stream
    // failed, so the caller knows to discard them; readBytes does that.
    expect(received.length, lessThan(200000));
    await expectVaultError(
      repository.readBytes(item.id),
      VaultError.wrongSecretOrCorrupted,
    );
  });

  testWidgets('video playback file is wiped on lock', (_) async {
    const passphrase = 'playback test';
    await repository.createVault(utf8Bytes(passphrase));
    await repository.unlock(utf8Bytes(passphrase));
    final data = Uint8List.fromList(List.generate(100000, (i) => i % 7));
    final item = await repository.importBytes(
      Uint8List.fromList(data),
      const ImportOptions(name: 'clip.mp4', kind: ItemKind.video, createdAt: 0),
    );

    final file = await repository.openForPlayback(item.id);
    expect(file.path.endsWith('.mp4'), isTrue);
    expect(file.path.contains('clip'), isFalse);
    expect(await file.readAsBytes(), data);

    await repository.lock();
    expect(file.existsSync(), isFalse);
    expect(playbackDir.listSync(), isEmpty);
  });

  testWidgets('a decoy vault opens with its own passphrase only', (_) async {
    await repository.createVault(utf8Bytes('real one'));
    final decoy = await repository.createVault(utf8Bytes('decoy one'));
    await expectVaultError(
      repository.createVault(utf8Bytes('real one')),
      VaultError.passphraseInUse,
    );

    await repository.unlock(utf8Bytes('real one'));
    await repository.importBytes(
      utf8Bytes('secret'),
      const ImportOptions(name: 'real.txt', kind: ItemKind.file, createdAt: 0),
    );

    expect(await repository.unlock(utf8Bytes('decoy one')), decoy.vaultId);
    expect(await repository.list(), isEmpty);
  });
}
