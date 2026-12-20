import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path_provider/path_provider.dart';
import 'package:vault/src/rust/api/vault.dart' as bridge;

export 'package:vault/src/rust/api/vault.dart' show PhotoSummary, VaultError;

/// The app's only way into the vault. Wraps the Rust bridge so widgets and
/// tests never call it directly.
///
/// Holds no keys and no handle to them: the store and its keys live in Rust.
/// Calls that return a `Future` run on a Rust worker thread, off the UI
/// isolate. Failures are thrown as [bridge.VaultError], which carries no
/// data.
abstract interface class VaultRepository {
  /// Opens the store in the app's private storage. Call before anything
  /// else.
  Future<void> open();

  /// Number of vaults in this install (zero before the first is created).
  Future<int> vaultCount();

  /// Creates a vault and unlocks it. Returns the 24-word recovery phrase,
  /// to show once.
  Future<List<String>> createVault(String passphrase);

  /// Unlocks the vault that [passphrase] opens.
  Future<void> unlock(String passphrase);

  /// Locks and zeroizes keys in Rust. Synchronous so it can run while the
  /// app is going to the background.
  void lock();

  /// Whether a vault is unlocked in Rust.
  bool isUnlocked();

  /// Encrypts a photo into the unlocked vault. Returns its item id.
  Future<String> importPhoto({
    required String name,
    required Uint8List bytes,
    int? createdAt,
  });

  /// Photos in the unlocked vault, newest first.
  Future<List<bridge.PhotoSummary>> listPhotos();

  /// Decrypted thumbnail JPEG, if the item has one. Memory only.
  Future<Uint8List?> readThumbnail(String id);

  /// Decrypted item content. Memory only.
  Future<Uint8List> readItem(String id);
}

/// [VaultRepository] backed by `vault_core` through flutter_rust_bridge.
class BridgeVaultRepository implements VaultRepository {
  /// [rootDir] returns the directory that holds the vaults. Defaults to a
  /// folder in the app's private support directory.
  BridgeVaultRepository({Future<String> Function()? rootDir})
      : _rootDir = rootDir ?? _defaultRootDir;

  final Future<String> Function() _rootDir;

  static Future<String> _defaultRootDir() async {
    final support = await getApplicationSupportDirectory();
    return '${support.path}/vaultnest';
  }

  @override
  Future<void> open() async {
    await bridge.openStore(rootDir: await _rootDir());
  }

  @override
  Future<int> vaultCount() => bridge.vaultCount();

  @override
  Future<List<String>> createVault(String passphrase) =>
      _withBytes(passphrase, (bytes) => bridge.createVault(passphrase: bytes));

  @override
  Future<void> unlock(String passphrase) =>
      _withBytes(passphrase, (bytes) => bridge.unlock(passphrase: bytes));

  @override
  void lock() => bridge.lock();

  @override
  bool isUnlocked() => bridge.isUnlocked();

  @override
  Future<String> importPhoto({
    required String name,
    required Uint8List bytes,
    int? createdAt,
  }) =>
      bridge.importPhoto(name: name, createdAt: createdAt, bytes: bytes);

  @override
  Future<List<bridge.PhotoSummary>> listPhotos() => bridge.listPhotos();

  @override
  Future<Uint8List?> readThumbnail(String id) =>
      bridge.readThumbnail(itemId: id);

  @override
  Future<Uint8List> readItem(String id) => bridge.readItem(itemId: id);

  /// Encodes [passphrase] as UTF-8 for Rust, which zeroizes its copy, and
  /// zero-fills the Dart bytes afterwards. The Dart `String` itself cannot
  /// be wiped; callers should drop it promptly.
  static Future<T> _withBytes<T>(
    String passphrase,
    Future<T> Function(Uint8List bytes) call,
  ) async {
    final bytes = utf8.encode(passphrase);
    try {
      return await call(bytes);
    } finally {
      bytes.fillRange(0, bytes.length, 0);
    }
  }
}

/// The vault repository. Tests override it with a fake.
final vaultRepositoryProvider = Provider<VaultRepository>(
  (ref) => BridgeVaultRepository(),
);
