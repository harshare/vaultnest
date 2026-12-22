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
  final Map<String, Map<String, (VaultItem, Uint8List)>> _itemsOf = {};

  /// The open vault's items.
  Map<String, (VaultItem, Uint8List)> get _items =>
      _itemsOf.putIfAbsent(_open, () => {});

  /// The vault opened last: `v1`, or `decoy`.
  String _open = 'v1';

  /// Opens the decoy, if there is one.
  String? decoyPassphrase;
  int _nextId = 0;

  /// Ids whose deletion fails.
  final Set<String> undeletable = {};
  bool _unlocked = false;
  int lockCalls = 0;

  /// Completes the next unlock; lets tests observe the unlocking state.
  Completer<void>? unlockGate;

  @override
  bool get isUnlocked => _unlocked;

  /// Whether the open vault has a platform slot (biometric unlock).
  bool platformKeyEnrolled = false;

  /// Simulates Kotlin + Rust unlocking the vault with the platform key.
  void unlockNatively() => _opened('v1');

  @override
  String? get currentVaultId => _unlocked ? _open : null;

  @override
  Future<bool> hasPlatformKey() async {
    _requireUnlocked();
    return platformKeyEnrolled && _open == 'v1';
  }

  @override
  Future<void> removePlatformKey() async {
    _requireUnlocked();
    platformKeyEnrolled = false;
  }

  bool keepsLocation = false;

  @override
  Future<bool> cameraKeepsLocation() async {
    _requireUnlocked();
    return keepsLocation;
  }

  @override
  Future<void> setCameraKeepsLocation({required bool keep}) async {
    _requireUnlocked();
    keepsLocation = keep;
  }

  /// What [recoveryPhraseConfirmed] reports; [createVault] clears it.
  bool phraseConfirmed = true;

  /// The 24 words that open the vault.
  String recoveryWords = fakeWords('word');

  /// What [unlockDelay] returns, and [unlock] enforces.
  Duration delay = Duration.zero;

  /// Wrong attempts since the last unlock.
  int failures = 0;
  int _failuresBefore = 0;

  /// Makes this call fail with [VaultError.storage].
  bool failWrites = false;

  static String fakeWords(String prefix) =>
      [for (var i = 1; i <= 24; i++) '$prefix$i'].join(' ');

  void _opened(String vault) {
    _open = vault;
    _failuresBefore = failures;
    failures = 0;
    _changeAllowed = false;
    _unlocked = true;
  }

  void _write() {
    _requireUnlocked();
    if (failWrites) throw const VaultException(VaultError.storage);
  }

  @override
  Future<Duration> unlockDelay() async => delay;

  @override
  Future<int> failedAttemptsBeforeUnlock() async => _failuresBefore;

  // Length only; the real rules are tested in vault_core.
  @override
  SecretStrength checkPin(Uint8List pin) => pin.length < 6
      ? SecretStrength.tooShort
      : String.fromCharCodes(pin) == '123456'
          ? SecretStrength.weak
          : SecretStrength.fair;

  @override
  SecretStrength checkPattern(Uint8List pattern) =>
      pattern.length < 'pattern:'.length + 6
          ? SecretStrength.tooShort
          : String.fromCharCodes(pattern) == 'pattern:0124678'
              ? SecretStrength.weak
              : SecretStrength.fair;

  @override
  SecretStrength checkPassphrase(Uint8List passphrase) => passphrase.length < 8
      ? SecretStrength.tooShort
      : String.fromCharCodes(passphrase) == 'password'
          ? SecretStrength.weak
          : SecretStrength.strong;

  /// As in Rust: a change needs the current secret or the recovery phrase.
  bool _changeAllowed = false;

  @override
  Future<void> verifyPassphrase(Uint8List passphrase) async {
    _requireUnlocked();
    if (delay > Duration.zero) {
      throw const VaultException(VaultError.tooManyAttempts);
    }
    _changeAllowed = String.fromCharCodes(passphrase) ==
        (_open == 'v1' ? this.passphrase : decoyPassphrase);
    if (!_changeAllowed) {
      failures++;
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
    failures = 0;
  }

  @override
  Future<void> changePassphrase(Uint8List passphrase) async {
    _write();
    if (!_changeAllowed) throw const VaultException(VaultError.internal);
    _changeAllowed = false;
    this.passphrase = String.fromCharCodes(passphrase);
  }

  @override
  Future<String> createDecoy(Uint8List passphrase) async {
    _write();
    if (!_changeAllowed) throw const VaultException(VaultError.internal);
    final secret = String.fromCharCodes(passphrase);
    if (secret == this.passphrase || secret == decoyPassphrase) {
      throw const VaultException(VaultError.passphraseInUse);
    }
    _changeAllowed = false;
    platformKeyEnrolled = false;
    decoyPassphrase = secret;
    return fakeWords('decoy');
  }

  @override
  Future<bool> hasDecoy() async {
    _requireUnlocked();
    return decoyPassphrase != null && _open == 'v1';
  }

  @override
  Future<void> removeDecoy() async {
    _write();
    decoyPassphrase = null;
    _itemsOf.remove('decoy');
  }

  @override
  Future<String> renewRecoveryPhrase() async {
    _write();
    phraseConfirmed = false;
    return recoveryWords = fakeWords('fresh');
  }

  @override
  Future<bool> recoveryPhraseConfirmed() async {
    _requireUnlocked();
    return phraseConfirmed;
  }

  @override
  Future<void> confirmRecoveryPhrase() async {
    _write();
    phraseConfirmed = true;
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
    phraseConfirmed = false;
    return CreatedVault(vaultId: 'v1', recoveryWords: recoveryWords);
  }

  @override
  Future<String> unlock(Uint8List bytes) async {
    await unlockGate?.future;
    if (delay > Duration.zero) {
      throw const VaultException(VaultError.tooManyAttempts);
    }
    final secret = String.fromCharCodes(bytes);
    if (secret != passphrase && secret != decoyPassphrase) {
      failures++;
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
    _opened(secret == passphrase ? 'v1' : 'decoy');
    return _open;
  }

  @override
  Future<String> unlockWithRecoveryPhrase(String words) async {
    if (words.split(' ').length != 24) {
      throw const VaultException(VaultError.invalidRecoveryPhrase);
    }
    if (words != recoveryWords) {
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
    _opened('v1');
    _changeAllowed = true;
    return 'v1';
  }

  @override
  Future<void> lock() async {
    lockCalls++;
    _unlocked = false;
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
      albumId: options.albumId,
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

  /// How often a thumbnail was decrypted.
  int thumbnailReads = 0;

  @override
  Future<Uint8List?> readThumbnail(String id) async {
    _requireUnlocked();
    thumbnailReads++;
    // A copy, because the caller zeroes it.
    return thumbnail == null ? null : Uint8List.fromList(thumbnail!);
  }

  /// Ids that don't read back.
  final Set<String> damaged = {};

  @override
  Future<void> verify(String id) async {
    _requireUnlocked();
    if (damaged.contains(id)) {
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
  }

  final Map<String, VaultAlbum> _albums = {};

  @override
  Future<String> createAlbum(String name) async {
    _write();
    final id = 'album${_albums.length}';
    _albums[id] = VaultAlbum(id: id, name: name, createdAt: 0);
    return id;
  }

  @override
  Future<void> renameAlbum(String id, String name) async {
    _write();
    _albums[id] = VaultAlbum(id: id, name: name, createdAt: 0);
  }

  @override
  Future<void> deleteAlbum(String id) async {
    _write();
    _albums.remove(id);
    for (final (item, _) in [..._items.values]) {
      if (item.albumId == id) await setItemAlbum(item.id, null);
    }
  }

  @override
  Future<List<VaultAlbum>> listAlbums() async {
    _requireUnlocked();
    return [..._albums.values];
  }

  @override
  Future<void> setItemAlbum(String id, String? albumId) async {
    _write();
    final (item, bytes) = _items[id]!;
    _items[id] = (
      VaultItem(
        id: item.id,
        kind: item.kind,
        name: item.name,
        albumId: albumId,
        createdAt: item.createdAt,
        size: item.size,
        hasThumbnail: item.hasThumbnail,
      ),
      bytes,
    );
  }

  /// The open vault's backup. Tests change it directly.
  BackupStatus? backup;

  /// Calls that change the backup, in order.
  final List<String> backupCalls = [];

  void _changeBackup(
    String call, {
    bool? wifiOnly,
    bool? passphraseOpens,
    bool? deleting,
    bool keepProblem = false,
  }) {
    _write();
    backupCalls.add(call);
    final old = backup;
    backup = BackupStatus(
      wifiOnly: wifiOnly ?? old?.wifiOnly ?? true,
      passphraseOpens: passphraseOpens ?? old?.passphraseOpens ?? false,
      lastBackup: old?.lastBackup,
      size: old?.size ?? 0,
      pending: true,
      deleting: deleting ?? false,
      problem: keepProblem ? old?.problem : null,
    );
  }

  @override
  Future<void> enableBackup({required bool wifiOnly}) async =>
      _changeBackup('enable', wifiOnly: wifiOnly);

  @override
  Future<void> disableBackup() async =>
      _changeBackup('disable', deleting: true);

  @override
  Future<BackupStatus?> backupStatus() async {
    _requireUnlocked();
    return backup;
  }

  @override
  Future<void> setBackupPassphrase({required bool opens}) async =>
      _changeBackup('passphrase', passphraseOpens: opens);

  @override
  Future<void> prepareBackup() async =>
      _changeBackup('prepare', keepProblem: true);

  @override
  Future<void> takeOverBackup() async => _changeBackup('takeOver');

  @override
  Future<void> dismissBackupWarning() async => _changeBackup('dismiss');

  /// What a restore finds.
  BackupSummary stored =
      const BackupSummary(createdAt: 1766300000, items: 12, size: 3400000);

  /// Whether [passphrase] opens the stored backup, not just the words.
  bool storedOpensWithPassphrase = false;
  bool? _restoring;
  bool? restoredWithoutDamaged;

  /// Whether Rust would hold the key of a backup being restored.
  bool get isRestoring => _restoring != null;

  @override
  Future<BackupSummary> openBackup(Uint8List bytes) async {
    if (!storedOpensWithPassphrase ||
        String.fromCharCodes(bytes) != passphrase) {
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
    _restoring = false;
    return stored;
  }

  @override
  Future<BackupSummary> openBackupWithRecoveryPhrase(String words) async {
    if (words != recoveryWords) {
      throw const VaultException(VaultError.wrongSecretOrCorrupted);
    }
    _restoring = true;
    return stored;
  }

  @override
  Future<String> finishRestore({required bool withoutDamaged}) async {
    final byWords = _restoring;
    if (byWords == null) throw const VaultException(VaultError.locked);
    _restoring = null;
    if (failWrites) throw const VaultException(VaultError.storage);
    restoredWithoutDamaged = withoutDamaged;
    hasVault = true;
    _opened('v1');
    _changeAllowed = byWords;
    return 'v1';
  }

  @override
  void cancelRestore() => _restoring = null;
}
