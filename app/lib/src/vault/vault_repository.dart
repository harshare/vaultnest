import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/documents.dart' as rust;
import 'package:vault/src/rust/api/expiry.dart';
import 'package:vault/src/rust/api/files.dart';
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

  /// Which of the typed recovery words are not on the public list, counted
  /// from 0. Says nothing about any vault.
  List<int> unknownRecoveryWords(String words);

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

  /// Creates a decoy for the open vault and returns its own 24 words (show
  /// once). Rust refuses unless [verifyPassphrase] succeeded, and turns
  /// biometric unlock off for the open vault. Zeroes [passphrase] afterwards.
  Future<String> createDecoy(Uint8List passphrase);

  /// Whether the open vault has a decoy. In the decoy itself this is false.
  Future<bool> hasDecoy();

  /// Deletes the open vault's decoy with everything in it. The next
  /// background run deletes its backup.
  Future<void> removeDecoy();

  /// Makes a new recovery phrase for the open vault and returns its 24 words
  /// (show once). The old phrase works until [confirmRecoveryPhrase]. Rust
  /// refuses unless [verifyPassphrase] succeeded or the current phrase was
  /// never confirmed.
  Future<String> renewRecoveryPhrase();

  /// Forgets that new phrase. The old one stays.
  Future<void> cancelRecoveryPhrase();

  /// Whether the user confirmed writing down the current recovery phrase.
  Future<bool> recoveryPhraseConfirmed();

  /// Records that they did. A new phrase from [renewRecoveryPhrase] replaces
  /// the old one now.
  Future<void> confirmRecoveryPhrase();

  /// Whether the in-vault camera notes where photos and videos were taken.
  /// Off unless the user turned it on for the open vault.
  Future<bool> cameraKeepsLocation();

  /// Changes that.
  Future<void> setCameraKeepsLocation({required bool keep});

  /// What the open vault's documents may show while it is locked: reminders
  /// and the widget. Off unless the user turned it on.
  Future<ExpirySettings> expirySettings();

  /// Changes that. Rust refuses to turn something on while the vault has a
  /// decoy, and [createDecoy] turns it off.
  Future<void> setExpirySettings(ExpirySettings settings);

  /// Locks, zeroizing keys, metadata and the index in Rust. Running imports,
  /// exports and reads are stopped, not waited for.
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

  /// The first [length] bytes of an item, or all if it is shorter. At most
  /// 4 MiB.
  Future<Uint8List> readStart(String id, int length);

  /// What a Word, PowerPoint or Excel file says. Throws
  /// [VaultError.invalidInput] if it can't be read.
  Future<OfficeText> readOffice(String id);

  /// Checks that an item reads back in full. Call before the user deletes the
  /// original it was imported from.
  Future<void> verify(String id);

  /// Decrypted thumbnail (JPEG), if the item has one.
  Future<Uint8List?> readThumbnail(String id);

  Future<String> createAlbum(String name);
  Future<void> renameAlbum(String id, String name);
  Future<void> deleteAlbum(String id);
  Future<List<VaultAlbum>> listAlbums();
  Future<void> setItemAlbum(String id, String? albumId);

  /// The pages of the scan that is being made, in order. Android adds them
  /// (`VaultCamera.scanPage`, `MediaTransfer.scan`). They are only in memory,
  /// and [lock] wipes them.
  List<ScannedPage> scanPages();

  /// Most pages a scan can have.
  int get maxScanPages;

  /// The photo that a page of the scan is cut from (JPEG).
  Future<Uint8List> scanPhoto(int page);

  /// A page of the scan, cut out and straightened (JPEG), at most [maxSide]
  /// pixels long.
  Future<Uint8List> scanPreview(int page, {required int maxSide});

  /// Changes how a page is cut out; see [ScannedPage]. Throws
  /// [VaultError.invalidInput] if the corners don't form a page.
  void adjustScanPage(int page, List<double> corners, int quarterTurns);

  /// Takes a page out of the scan.
  void removeScanPage(int page);

  /// Drops the scan.
  void clearScan();

  /// Saves the scan as a document: a PDF, and a picture of each page. The
  /// scan stays if that fails. With an empty [name], it is named once it is
  /// recognised.
  Future<VaultItem> saveScan(String name, DocumentDetails details);

  /// A document's fields, with its full number.
  Future<DocumentDetails> documentDetails(String id);

  /// Changes a document's name and fields.
  Future<void> updateDocument(String id, String name, DocumentDetails details);

  /// The picture (JPEG) of a document's page, counted from 0.
  Future<Uint8List> readPage(String id, int page);

  /// Reads the text of one page that hasn't been read yet, which takes
  /// seconds, and makes it searchable. After a document's last page, its empty
  /// fields are filled in with what the pages say. Returns the document's id,
  /// or null if every page is done. [lock] stops it.
  Future<String?> readNextText();

  /// Where a document's pages show its number, its machine-readable zone, a
  /// date of birth or a signature. Pages that haven't been read have none.
  Future<List<SensitiveArea>> sensitiveAreas(String id);

  /// Starts a copy of a document to hand out, in place of the last one, and
  /// returns its id. It is only in memory, and [lock] wipes it. `SafeShare`
  /// shares it.
  Future<int> startSafeCopy();

  /// Adds a page of a document to the copy. What is [black], and the [stamp],
  /// become part of the picture. Throws if that copy was dropped meanwhile.
  Future<void> addSafePage(
    int copy,
    String id,
    int page, {
    required List<PageArea> black,
    StampPicture? stamp,
  });

  /// A finished page of the copy (JPEG), exactly as it is shared.
  Future<Uint8List> safePage(int copy, int page);

  /// Drops the copy. What was shared already isn't affected.
  void clearSafeCopy();

  /// Turns encrypted backup on for the open vault, or changes whether it
  /// waits for Wi-Fi. `BackupService` does the uploading.
  Future<void> enableBackup({required bool wifiOnly});

  /// Turns it off. The next background run deletes what is stored.
  Future<void> disableBackup();

  /// The open vault's backup, or null if it is off.
  Future<BackupStatus?> backupStatus();

  /// Lets the PIN, pattern or passphrase open the backup too, not just the
  /// recovery phrase. Needs the current one, and zeroes [passphrase]
  /// afterwards.
  Future<void> allowBackupPassphrase(Uint8List passphrase);

  /// Turns that off.
  Future<void> forbidBackupPassphrase();

  /// Seals what the next backup uploads, if the vault changed. [lock] does
  /// this too.
  Future<void> prepareBackup();

  /// Lets this phone replace what another phone backed up.
  Future<void> takeOverBackup();

  /// Forgets a [BackupProblem.rolledBack] warning.
  Future<void> dismissBackupWarning();

  /// Finds the backup that [passphrase] opens, among those
  /// `BackupService.fetchBackups` got. Zeroes [passphrase] afterwards.
  Future<BackupSummary> openBackup(Uint8List passphrase);

  /// Same with the 24-word recovery phrase.
  Future<BackupSummary> openBackupWithRecoveryPhrase(String words);

  /// Puts the vault that `BackupService.downloadBackup` got in place, opens
  /// it and returns its id. Fails if items are damaged, unless
  /// [withoutDamaged] leaves them out.
  Future<String> finishRestore({required bool withoutDamaged});

  /// Stops a restore and drops its key. The next one continues with what was
  /// downloaded.
  void cancelRestore();
}

/// [VaultRepository] backed by the Rust core.
class BridgeVaultRepository implements VaultRepository {
  BridgeVaultRepository._(this._api);

  /// Opens the vault store in [root] (app-private support directory).
  static Future<BridgeVaultRepository> open({
    required Directory root,
  }) async {
    final api = await VaultApi.open(root: root.path);
    return BridgeVaultRepository._(api);
  }

  final VaultApi _api;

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
  List<int> unknownRecoveryWords(String words) =>
      rust.unknownRecoveryWords(words: words);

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
  Future<String> createDecoy(Uint8List passphrase) async {
    try {
      return await _guard(_api.createDecoy(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<bool> hasDecoy() => _guard(_api.hasDecoy());

  @override
  Future<void> removeDecoy() => _guard(_api.removeDecoy());

  @override
  Future<String> renewRecoveryPhrase() => _guard(_api.renewRecoveryPhrase());

  @override
  Future<void> cancelRecoveryPhrase() => _guard(_api.cancelRecoveryPhrase());

  @override
  Future<bool> recoveryPhraseConfirmed() =>
      _guard(_api.recoveryPhraseConfirmed());

  @override
  Future<void> confirmRecoveryPhrase() => _guard(_api.confirmRecoveryPhrase());

  @override
  Future<bool> cameraKeepsLocation() => _guard(_api.cameraKeepsLocation());

  @override
  Future<void> setCameraKeepsLocation({required bool keep}) =>
      _guard(_api.setCameraKeepsLocation(keep: keep));

  @override
  Future<ExpirySettings> expirySettings() => _guard(_api.expirySettings());

  @override
  Future<void> setExpirySettings(ExpirySettings settings) =>
      _guard(_api.setExpirySettings(settings: settings));

  @override
  Future<void> lock() => _guard(_api.lock());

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
  Future<Uint8List> readStart(String id, int length) =>
      _guard(_api.readStart(id: id, length: length));

  @override
  Future<OfficeText> readOffice(String id) => _guard(_api.readOffice(id: id));

  @override
  Future<void> verify(String id) => _guard(_api.verify(id: id));

  @override
  Future<Uint8List?> readThumbnail(String id) =>
      _guard(_api.readThumbnail(id: id));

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

  @override
  List<ScannedPage> scanPages() => _api.scanPages();

  @override
  int get maxScanPages => rust.maxScanPages();

  @override
  Future<Uint8List> scanPhoto(int page) => _guard(_api.scanPhoto(id: page));

  @override
  Future<Uint8List> scanPreview(int page, {required int maxSide}) =>
      _guard(_api.scanPreview(id: page, maxSide: maxSide));

  @override
  void adjustScanPage(int page, List<double> corners, int quarterTurns) {
    try {
      _api.adjustScanPage(
        id: page,
        corners: corners,
        quarterTurns: quarterTurns,
      );
    } on VaultError catch (error) {
      throw VaultException(error);
    }
  }

  @override
  void removeScanPage(int page) => _api.removeScanPage(id: page);

  @override
  void clearScan() => _api.clearScan();

  @override
  Future<VaultItem> saveScan(String name, DocumentDetails details) => _guard(
        _api.saveScan(
          name: name,
          createdAt: DateTime.now().millisecondsSinceEpoch ~/ 1000,
          details: details,
        ),
      );

  @override
  Future<DocumentDetails> documentDetails(String id) =>
      _guard(_api.documentDetails(id: id));

  @override
  Future<void> updateDocument(
    String id,
    String name,
    DocumentDetails details,
  ) =>
      _guard(_api.updateDocument(id: id, name: name, details: details));

  @override
  Future<Uint8List> readPage(String id, int page) =>
      _guard(_api.readPage(id: id, page: page));

  @override
  Future<String?> readNextText() => _guard(_api.readNextText());

  @override
  Future<List<SensitiveArea>> sensitiveAreas(String id) =>
      _guard(_api.sensitiveAreas(id: id));

  @override
  Future<int> startSafeCopy() => _guard(_api.startSafeCopy());

  @override
  Future<void> addSafePage(
    int copy,
    String id,
    int page, {
    required List<PageArea> black,
    StampPicture? stamp,
  }) =>
      _guard(
        _api.addSafePage(
          copy: copy,
          id: id,
          page: page,
          black: black,
          stamp: stamp,
        ),
      );

  @override
  Future<Uint8List> safePage(int copy, int page) =>
      _guard(_api.safePage(copy: copy, page: page));

  @override
  void clearSafeCopy() => _api.clearSafeCopy();

  @override
  Future<void> enableBackup({required bool wifiOnly}) =>
      _guard(_api.enableBackup(wifiOnly: wifiOnly));

  @override
  Future<void> disableBackup() => _guard(_api.disableBackup());

  @override
  Future<BackupStatus?> backupStatus() => _guard(_api.backupStatus());

  @override
  Future<void> allowBackupPassphrase(Uint8List passphrase) async {
    try {
      await _guard(_api.allowBackupPassphrase(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<void> forbidBackupPassphrase() =>
      _guard(_api.forbidBackupPassphrase());

  @override
  Future<void> prepareBackup() => _guard(_api.prepareBackup());

  @override
  Future<void> takeOverBackup() => _guard(_api.takeOverBackup());

  @override
  Future<void> dismissBackupWarning() => _guard(_api.dismissBackupWarning());

  @override
  Future<BackupSummary> openBackup(Uint8List passphrase) async {
    try {
      return await _guard(_api.openBackup(passphrase: passphrase));
    } finally {
      _zero(passphrase);
    }
  }

  @override
  Future<BackupSummary> openBackupWithRecoveryPhrase(String words) =>
      _guard(_api.openBackupWithRecoveryPhrase(words: words));

  @override
  Future<String> finishRestore({required bool withoutDamaged}) => _guard(
        _api.finishRestore(withoutDamaged: withoutDamaged, wifiOnly: true),
      );

  @override
  void cancelRestore() => _api.cancelRestore();

  static void _zero(Uint8List bytes) => bytes.fillRange(0, bytes.length, 0);

  static Future<T> _guard<T>(Future<T> call) => guardBridgeCall(call);
}

/// Converts what a call into Rust fails with into a [VaultException]. The text
/// of a panic is dropped: it can quote what was being worked on, and Flutter
/// logs exceptions that nobody catches.
@visibleForTesting
Future<T> guardBridgeCall<T>(Future<T> call) async {
  try {
    return await call;
  } on VaultError catch (error) {
    throw VaultException(error);
  } on FrbException {
    throw const VaultException(VaultError.internal);
  }
}
