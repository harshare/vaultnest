import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// In-memory [VaultRepository] for widget and unit tests. The correct
/// passphrase is [passphrase].
class FakeVaultRepository implements VaultRepository {
  FakeVaultRepository({
    this.passphrase = 'correct horse',
    this.hasVault = true,
    this.thumbnail,
  });

  String passphrase;

  /// Whether a vault exists; [createVault] sets it.
  bool hasVault;

  /// Returned as every item's thumbnail when set.
  final Uint8List? thumbnail;

  /// Names of imported items, in order.
  final List<String> importedNames = [];
  final Map<String, (VaultItem, Uint8List)> _items = {};
  int _nextId = 0;

  /// Ids whose deletion fails.
  final Set<String> undeletable = {};
  bool _unlocked = false;
  int lockCalls = 0;
  int wipeCalls = 0;

  /// Completes the next unlock; lets tests observe the unlocking state.
  Completer<void>? unlockGate;

  @override
  bool get isUnlocked => _unlocked;

  /// Whether the open vault has a platform slot (biometric unlock).
  bool platformKeyEnrolled = false;

  /// Simulates Kotlin + Rust unlocking the vault with the platform key.
  void unlockNatively() => _unlocked = true;

  @override
  String? get currentVaultId => _unlocked ? 'v1' : null;

  @override
  Future<bool> hasPlatformKey() async {
    _requireUnlocked();
    return platformKeyEnrolled;
  }

  @override
  Future<void> removePlatformKey() async {
    _requireUnlocked();
    platformKeyEnrolled = false;
  }

  @override
  Future<int> vaultCount() async => hasVault ? 1 : 0;

  @override
  Future<CreatedVault> createVault(Uint8List passphrase) async {
    if (passphrase.isEmpty) {
      throw const VaultException(VaultError.emptyPassphrase);
    }
    this.passphrase = String.fromCharCodes(passphrase);
    hasVault = true;
    return CreatedVault(
      vaultId: 'v1',
      recoveryWords: [for (var i = 1; i <= 24; i++) 'word$i'].join(' '),
    );
  }

  @override
  Future<String> unlock(Uint8List bytes) async {
    await unlockGate?.future;
    if (String.fromCharCodes(bytes) != passphrase) {
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
    _unlocked = true;
    return 'v1';
  }

  @override
  Future<String> unlockWithRecoveryPhrase(String words) async {
    if (words.split(' ').length != 24) {
      throw const VaultException(VaultError.invalidRecoveryPhrase);
    }
    _unlocked = true;
    return 'v1';
  }

  @override
  Future<void> lock() async {
    lockCalls++;
    _unlocked = false;
    await wipePlaybackFiles();
  }

  void _requireUnlocked() {
    if (!_unlocked) throw const VaultException(VaultError.locked);
  }

  @override
  Future<VaultItem> importBytes(Uint8List data, ImportOptions options) async {
    _requireUnlocked();
    final item = VaultItem(
      id: 'item${_nextId++}',
      kind: options.kind,
      name: options.name,
      createdAt: options.createdAt,
      size: data.length,
      hasThumbnail: thumbnail != null,
    );
    _items[item.id] = (item, Uint8List.fromList(data));
    importedNames.add(options.name);
    return item;
  }

  @override
  Future<VaultItem> importFile(String path, ImportOptions options) async =>
      await importBytes(await File(path).readAsBytes(), options);

  @override
  Future<List<VaultItem>> list({String? albumId, ItemKind? kind}) async {
    _requireUnlocked();
    return [for (final (item, _) in _items.values) item];
  }

  @override
  Future<List<VaultItem>> search(String query) async {
    _requireUnlocked();
    final q = query.toLowerCase();
    return [
      for (final (item, _) in _items.values)
        if (item.name.toLowerCase().contains(q)) item,
    ];
  }

  @override
  Future<void> delete(String id) async {
    _requireUnlocked();
    if (undeletable.contains(id)) {
      throw const VaultException(VaultError.storage);
    }
    if (_items.remove(id) == null) {
      throw const VaultException(VaultError.notFound);
    }
  }

  @override
  Stream<Uint8List> readStream(String id) async* {
    _requireUnlocked();
    final entry = _items[id];
    if (entry == null) throw const VaultException(VaultError.notFound);
    yield entry.$2;
  }

  @override
  Future<Uint8List> readBytes(String id) async {
    final chunks = await readStream(id).toList();
    return Uint8List.fromList([for (final c in chunks) ...c]);
  }

  @override
  Future<Uint8List?> readThumbnail(String id) async {
    _requireUnlocked();
    return thumbnail;
  }

  @override
  Future<File> openForPlayback(String id) =>
      throw UnsupportedError('not in fake');

  @override
  Future<void> wipePlaybackFiles() async => wipeCalls++;

  @override
  Future<String> createAlbum(String name) async => 'album';

  @override
  Future<void> renameAlbum(String id, String name) async {}

  @override
  Future<void> deleteAlbum(String id) async {}

  @override
  Future<List<VaultAlbum>> listAlbums() async => const [];

  @override
  Future<void> setItemAlbum(String id, String? albumId) async {}
}
