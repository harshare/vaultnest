import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/rust/api/vault.dart' as rust;

/// A failed vault operation. [code] is deliberately coarse: it never says
/// which secret was wrong or why decryption failed.
class VaultException implements Exception {
  const VaultException(this.code);

  final VaultError code;

  @override
  String toString() => 'VaultException(${code.name})';
}

/// Everything the app does with vaults goes through this interface, so it
/// can be faked in widget tests.
///
/// All work runs in Rust on flutter_rust_bridge's thread pool; these calls
/// only await results and never block the UI isolate.
abstract interface class VaultRepository {
  /// Number of vaults in this install (zero before the first is created).
  /// Not secret: the vault directories are visible on disk.
  Future<int> vaultCount();

  /// Creates a locked vault. Zeroes [passphrase] afterwards.
  Future<CreatedVault> createVault(Uint8List passphrase);

  /// Unlocks whichever vault [passphrase] opens and returns its id.
  /// Zeroes [passphrase] afterwards. Throws [VaultException].
  Future<String> unlock(Uint8List passphrase);

  /// Unlocks with the 24-word recovery phrase.
  Future<String> unlockWithRecoveryPhrase(String words);

  /// How long until [unlock] or [verifyPassphrase] accepts another attempt;
  /// zero if it does now.
  Future<Duration> unlockDelay();

  /// Wrong attempts between the previous unlock and the current one.
  Future<int> failedAttemptsBeforeUnlock();

  /// Rates a new PIN. Zeroes [pin] afterwards.
  SecretStrength checkPin(Uint8List pin);

  /// Rates a new unlock pattern (see `encodePattern`). Zeroes [pattern]
  /// afterwards.
  SecretStrength checkPattern(Uint8List pattern);

  /// Rates a new passphrase. Zeroes [passphrase] afterwards.
  SecretStrength checkPassphrase(Uint8List passphrase);

  /// Checks the open vault's current PIN, pattern or passphrase, which
  /// allows one [changePassphrase]. Wrong ones count towards [unlockDelay].
  /// Zeroes [passphrase] afterwards.
  Future<void> verifyPassphrase(Uint8List passphrase);

  /// Replaces the open vault's PIN, pattern or passphrase. Rust refuses
  /// unless [verifyPassphrase] succeeded or the vault was opened with the
  /// recovery phrase. Zeroes [passphrase] afterwards.
  Future<void> changePassphrase(Uint8List passphrase);

  /// Replaces the open vault's recovery phrase and returns the new 24 words
  /// (show once). The old phrase stops working.
  Future<String> renewRecoveryPhrase();

  /// Whether the user confirmed writing down the current recovery phrase.
  Future<bool> recoveryPhraseConfirmed();

  /// Records that they did.
  Future<void> confirmRecoveryPhrase();

  /// Locks (zeroizing keys, metadata and the index in Rust) and wipes any
  /// plaintext playback files.
  Future<void> lock();

  /// Whether a vault is unlocked.
  bool get isUnlocked;

  /// The open vault's id, or null when locked. Read after a biometric
  /// unlock, which happens in Kotlin and Rust, outside Dart.
  String? get currentVaultId;

  /// Whether the open vault has biometric unlock enrolled. Only the open
  /// vault is reported, so a decoy reveals nothing about other vaults.
  Future<bool> hasPlatformKey();

  /// Removes biometric unlock from the open vault.
  Future<void> removePlatformKey();

  Future<VaultItem> importBytes(Uint8List data, ImportOptions options);
  Future<VaultItem> importFile(String path, ImportOptions options);
  Future<List<VaultItem>> list({String? albumId, ItemKind? kind});
  Future<List<VaultItem>> search(String query);
  Future<void> delete(String id);

  /// Decrypted content, streamed in chunks of up to 64 KiB. If the stream
  /// ends with an error, discard everything received.
  Stream<Uint8List> readStream(String id);

  /// Decrypted content in memory (for images). Never touches disk.
  Future<Uint8List> readBytes(String id);

  /// Decrypted thumbnail (JPEG), if the item has one.
  Future<Uint8List?> readThumbnail(String id);

  /// Writes a plaintext copy for players that need a file path (video).
  /// Wiped by [wipePlaybackFiles] on lock, on background and at launch.
  Future<File> openForPlayback(String id);

  /// Overwrites and deletes every plaintext playback file.
  Future<void> wipePlaybackFiles();

  Future<String> createAlbum(String name);
  Future<void> renameAlbum(String id, String name);
  Future<void> deleteAlbum(String id);
  Future<List<VaultAlbum>> listAlbums();
  Future<void> setItemAlbum(String id, String? albumId);
}

/// [VaultRepository] backed by the Rust core.
class BridgeVaultRepository implements VaultRepository {
  BridgeVaultRepository._(this._api, this._playbackDir);

  /// Opens the vault store in [root] (app-private support directory). Video
  /// playback files go in [playbackDir] (app-private cache directory, which
  /// is excluded from backups).
  static Future<BridgeVaultRepository> open({
    required Directory root,
    required Directory playbackDir,
  }) async {
    final api = await VaultApi.open(root: root.path);
    return BridgeVaultRepository._(api, playbackDir);
  }

  final VaultApi _api;
  final Directory _playbackDir;

  @override
  Future<int> vaultCount() => _guard(_api.vaultCount());

  @override
  Future<CreatedVault> createVault(Uint8List passphrase) async {
    try {
      return await _guard(_api.createVault(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<String> unlock(Uint8List passphrase) async {
    try {
      return await _guard(_api.unlock(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<String> unlockWithRecoveryPhrase(String words) =>
      _guard(_api.unlockWithRecoveryPhrase(words: words));

  @override
  Future<Duration> unlockDelay() async =>
      Duration(seconds: await _guard(_api.unlockDelaySeconds()));

  @override
  Future<int> failedAttemptsBeforeUnlock() =>
      _guard(_api.failedAttemptsBeforeUnlock());

  @override
  SecretStrength checkPin(Uint8List pin) {
    try {
      return rust.checkPin(pin: pin);
    } finally {
      _zero(pin);
    }
  }

  @override
  SecretStrength checkPattern(Uint8List pattern) {
    try {
      return rust.checkPattern(pattern: pattern);
    } finally {
      _zero(pattern);
    }
  }

  @override
  SecretStrength checkPassphrase(Uint8List passphrase) {
    try {
      return rust.checkPassphrase(passphrase: passphrase);
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<void> verifyPassphrase(Uint8List passphrase) async {
    try {
      await _guard(_api.verifyPassphrase(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<void> changePassphrase(Uint8List passphrase) async {
    try {
      await _guard(_api.changePassphrase(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<String> renewRecoveryPhrase() => _guard(_api.renewRecoveryPhrase());

  @override
  Future<bool> recoveryPhraseConfirmed() =>
      _guard(_api.recoveryPhraseConfirmed());

  @override
  Future<void> confirmRecoveryPhrase() => _guard(_api.confirmRecoveryPhrase());

  @override
  Future<void> lock() async {
    try {
      await _guard(_api.lock());
    } finally {
      await wipePlaybackFiles();
    }
  }

  @override
  bool get isUnlocked => _api.isUnlocked();

  @override
  String? get currentVaultId => _api.currentVaultId();

  @override
  Future<bool> hasPlatformKey() => _guard(_api.hasPlatformKey());

  @override
  Future<void> removePlatformKey() => _guard(_api.removePlatformKey());

  @override
  Future<VaultItem> importBytes(Uint8List data, ImportOptions options) async {
    try {
      return await _guard(_api.importBytes(data: data, options: options));
    } finally {
      _zero(data);
    }
  }

  @override
  Future<VaultItem> importFile(String path, ImportOptions options) =>
      _guard(_api.importFile(path: path, options: options));

  @override
  Future<List<VaultItem>> list({String? albumId, ItemKind? kind}) =>
      _guard(_api.list(albumId: albumId, kind: kind));

  @override
  Future<List<VaultItem>> search(String query) =>
      _guard(_api.search(query: query));

  @override
  Future<void> delete(String id) => _guard(_api.delete(id: id));

  @override
  Stream<Uint8List> readStream(String id) async* {
    var completed = false;
    await for (final chunk in _api.readStream(id: id)) {
      if (chunk.error case final error?) throw VaultException(error);
      if (chunk.end) {
        completed = true;
        break;
      }
      yield chunk.data;
    }
    // A stream that stops without the final event is a failure, never a
    // shorter file.
    if (!completed) throw const VaultException(VaultError.internal);
  }

  @override
  Future<Uint8List> readBytes(String id) async {
    final builder = BytesBuilder(copy: false);
    try {
      await readStream(id).forEach(builder.add);
    } on Object {
      // Partial plaintext must not be used; clear what arrived.
      _zero(builder.takeBytes());
      rethrow;
    }
    return builder.takeBytes();
  }

  @override
  Future<Uint8List?> readThumbnail(String id) =>
      _guard(_api.readThumbnail(id: id));

  @override
  Future<File> openForPlayback(String id) async {
    final path = await _guard(
      _api.exportForPlayback(id: id, dir: _playbackDir.path),
    );
    return File(path);
  }

  @override
  Future<void> wipePlaybackFiles() async {
    await _guard(wipePlaintextDir(dir: _playbackDir.path));
  }

  @override
  Future<String> createAlbum(String name) =>
      _guard(_api.createAlbum(name: name));

  @override
  Future<void> renameAlbum(String id, String name) =>
      _guard(_api.renameAlbum(id: id, name: name));

  @override
  Future<void> deleteAlbum(String id) => _guard(_api.deleteAlbum(id: id));

  @override
  Future<List<VaultAlbum>> listAlbums() => _guard(_api.listAlbums());

  @override
  Future<void> setItemAlbum(String id, String? albumId) =>
      _guard(_api.setItemAlbum(id: id, albumId: albumId));

  static void _zero(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);

  /// Converts the bridge's error enum into a [VaultException].
  static Future<T> _guard<T>(Future<T> call) async {
    try {
      return await call;
    } on VaultError catch (error) {
      throw VaultException(error);
    }
  }
}
