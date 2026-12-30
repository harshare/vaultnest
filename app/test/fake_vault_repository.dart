import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/expiry.dart';
import 'package:vault/src/rust/api/files.dart';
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

  /// What each vault may show while it is locked.
  final Map<String, ExpirySettings> _expiry = {};

  static final _expiryOff = ExpirySettings(
    remind: false,
    daysBefore: Uint16List.fromList([90, 30, 7, 0]),
    widget: ExpiryWidget.off,
  );

  @override
  Future<ExpirySettings> expirySettings() async {
    _requireUnlocked();
    return _expiry[_open] ?? _expiryOff;
  }

  @override
  Future<void> setExpirySettings(ExpirySettings settings) async {
    _write();
    final isOn = settings.remind || settings.widget != ExpiryWidget.off;
    if (isOn && await hasDecoy()) {
      throw const VaultException(VaultError.invalidInput);
    }
    _expiry[_open] = ExpirySettings(
      remind: settings.remind,
      daysBefore: Uint16List.fromList(
        [...settings.daysBefore]..sort((a, b) => b.compareTo(a)),
      ),
      widget: settings.widget,
    );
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

  /// [prefix] with a letter from a to x.
  static String fakeWords(String prefix) => [
        for (var i = 0; i < 24; i++) '$prefix${String.fromCharCode(97 + i)}',
      ].join(' ');

  /// From [renewRecoveryPhrase], until it is confirmed.
  String? newRecoveryWords;

  /// Words with "typo" in them are not on the list.
  @override
  List<int> unknownRecoveryWords(String words) => [
        for (final (i, word) in words.split(' ').indexed)
          if (word.contains('typo')) i,
      ];

  void _opened(String vault) {
    _open = vault;
    _failuresBefore = failures;
    newRecoveryWords = null;
    failures = 0;
    _changeAllowed = false;
    _inSetup = false;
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
      pattern.length < 'pattern5:'.length + 6
          ? SecretStrength.tooShort
          : String.fromCharCodes(pattern) == 'pattern5:abcdeimquvwxy'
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
  bool _inSetup = false;

  /// As in Rust: needs the current secret, or a vault that is being set up.
  bool enrollPlatformKey() {
    if (!_changeAllowed && !_inSetup) return false;
    _changeAllowed = _inSetup = false;
    return platformKeyEnrolled = true;
  }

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
    _expiry.remove(_open);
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
    if (phraseConfirmed && !_changeAllowed) {
      throw const VaultException(VaultError.internal);
    }
    _changeAllowed = false;
    return newRecoveryWords = fakeWords('fresh');
  }

  @override
  Future<void> cancelRecoveryPhrase() async {
    _requireUnlocked();
    newRecoveryWords = null;
  }

  @override
  Future<bool> recoveryPhraseConfirmed() async {
    _requireUnlocked();
    return phraseConfirmed;
  }

  @override
  Future<void> confirmRecoveryPhrase() async {
    _write();
    recoveryWords = newRecoveryWords ?? recoveryWords;
    newRecoveryWords = null;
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
    _inSetup = !phraseConfirmed;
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
    _scan.clear();
    clearSafeCopy();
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
        if (item.name.toLowerCase().contains(q) ||
            (_texts[item.id]?.toLowerCase().contains(q) ?? false))
          item,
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
  Future<Uint8List> readStart(String id, int length) async {
    final bytes = await readBytes(id);
    return bytes.sublist(0, length.clamp(0, bytes.length));
  }

  /// What [readOffice] returns; it fails without.
  OfficeText? office;

  @override
  Future<OfficeText> readOffice(String id) async {
    _requireUnlocked();
    return office ?? (throw const VaultException(VaultError.invalidInput));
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

  final List<ScannedPage> _scan = [];
  int _nextPage = 0;

  /// Fields of the documents, and the text that was read on them.
  final Map<String, DocumentDetails> _details = {};
  final Map<String, String> _texts = {};

  /// What [readNextText] finds on every page.
  String textOnPages = '';

  /// What the pages of the next documents say, once all of them are read, and
  /// the name for a document without one.
  DocumentDetails? recognised;
  String recognisedName = 'Document';

  /// Completes the next [readNextText]; lets tests see it running.
  Completer<void>? readGate;

  /// Makes the running [readNextText] fail once it goes on, as after a lock.
  bool failNextRead = false;

  @override
  int maxScanPages = 30;

  /// What Android does once it has a photo of a page.
  int addScanPage() {
    _requireUnlocked();
    _scan.add(
      ScannedPage(
        id: _nextPage++,
        width: 300,
        height: 400,
        corners: Float64List.fromList([0.1, 0.1, 0.9, 0.1, 0.9, 0.9, 0.1, 0.9]),
        quarterTurns: 0,
      ),
    );
    return _scan.last.id;
  }

  @override
  List<ScannedPage> scanPages() => [..._scan];

  @override
  Future<Uint8List> scanPhoto(int page) async => Uint8List.fromList(thumbnail!);

  @override
  Future<Uint8List> scanPreview(int page, {required int maxSide}) async =>
      Uint8List.fromList(thumbnail!);

  @override
  void adjustScanPage(int page, List<double> corners, int quarterTurns) {
    // The real check is tested in vault_scan.
    if (corners[0] >= corners[2]) {
      throw const VaultException(VaultError.invalidInput);
    }
    final i = _scan.indexWhere((p) => p.id == page);
    _scan[i] = ScannedPage(
      id: page,
      width: _scan[i].width,
      height: _scan[i].height,
      corners: Float64List.fromList(corners),
      quarterTurns: quarterTurns,
    );
  }

  @override
  void removeScanPage(int page) => _scan.removeWhere((p) => p.id == page);

  @override
  void clearScan() => _scan.clear();

  @override
  Future<VaultItem> saveScan(String name, DocumentDetails details) async {
    _write();
    final item = addDocument(
      name.isEmpty ? 'Document' : name,
      pages: _scan.length,
      details: details,
    );
    _scan.clear();
    return item;
  }

  /// Puts a document into the open vault. Its pages haven't been read yet.
  VaultItem addDocument(
    String name, {
    int pages = 1,
    DocumentDetails details = const DocumentDetails(docType: ''),
  }) {
    final id = 'item${_nextId++}';
    _details[id] = details;
    return _putDocument(id, name, pages, unread: pages);
  }

  VaultItem _putDocument(
    String id,
    String name,
    int pages, {
    required int unread,
  }) {
    final details = _details[id]!;
    final number = details.number;
    final item = VaultItem(
      id: id,
      kind: ItemKind.document,
      name: name,
      createdAt: 0,
      size: 1000,
      hasThumbnail: thumbnail != null,
      document: DocumentInfo(
        docType: details.docType,
        holder: details.holder,
        expiryDate: details.expiryDate,
        maskedNumber: number == null
            ? null
            : '•••• ${number.substring(number.length - 4)}',
        pageCount: pages,
        unreadPages: unread,
        unchecked: details.unchecked,
      ),
    );
    _items[id] = (item, Uint8List(0));
    return item;
  }

  @override
  Future<DocumentDetails> documentDetails(String id) async {
    _requireUnlocked();
    return _details[id] ?? (throw const VaultException(VaultError.notFound));
  }

  @override
  Future<void> updateDocument(
    String id,
    String name,
    DocumentDetails details,
  ) async {
    _write();
    String? tidy(String? text) => (text ?? '').isEmpty ? null : text;
    _details[id] = DocumentDetails(
      docType: details.docType,
      holder: tidy(details.holder),
      number: tidy(details.number),
      nationality: tidy(details.nationality),
      birthDate: details.birthDate,
      issueDate: details.issueDate,
      expiryDate: details.expiryDate,
      dateQuestions: [
        for (final question in details.dateQuestions)
          if (switch (question.field) {
                DateField.birth => details.birthDate,
                DateField.issue => details.issueDate,
                DateField.expiry => details.expiryDate,
              } ==
              null)
            question,
      ],
      unchecked: details.unchecked,
    );
    final old = _items[id]!.$1.document!;
    _putDocument(id, name, old.pageCount, unread: old.unreadPages);
  }

  @override
  Future<Uint8List> readPage(String id, int page) async {
    _requireUnlocked();
    return Uint8List.fromList(thumbnail!);
  }

  @override
  Future<String?> readNextText() async {
    _requireUnlocked();
    for (final (item, _) in [..._items.values]) {
      final document = item.document;
      if (document == null || document.unreadPages == 0) continue;
      await readGate?.future;
      _requireUnlocked();
      if (failNextRead) {
        failNextRead = false;
        throw const VaultException(VaultError.locked);
      }
      _texts[item.id] = '${_texts[item.id] ?? ''} $textOnPages';
      final isLast = document.unreadPages == 1;
      if (isLast) _recognise(item.id);
      _putDocument(
        item.id,
        isLast && item.name == 'Document' ? recognisedName : item.name,
        document.pageCount,
        unread: document.unreadPages - 1,
      );
      return item.id;
    }
    return null;
  }

  /// Fills in what is empty. What counts as empty and what needs checking is
  /// tested in vault_core.
  void _recognise(String id) {
    final now = _details[id]!;
    final found = recognised;
    _details[id] = DocumentDetails(
      docType: now.docType.isEmpty ? found?.docType ?? 'other' : now.docType,
      holder: now.holder ?? found?.holder,
      number: now.number ?? found?.number,
      nationality: now.nationality ?? found?.nationality,
      birthDate: now.birthDate ?? found?.birthDate,
      issueDate: now.issueDate ?? found?.issueDate,
      expiryDate: now.expiryDate ?? found?.expiryDate,
      dateQuestions: found?.dateQuestions ?? const [],
      unchecked: found != null,
    );
  }

  /// What [sensitiveAreas] finds in every document whose pages were read.
  List<SensitiveArea> sensitive = [];

  @override
  Future<List<SensitiveArea>> sensitiveAreas(String id) async {
    _requireUnlocked();
    final unread = _items[id]?.$1.document?.unreadPages ?? 0;
    return unread > 0 ? const [] : [...sensitive];
  }

  /// The copy that is being made, or null.
  int? safeCopy;
  int _nextCopy = 100;

  /// Its pages.
  final List<SafePage> safePages = [];

  /// Runs before each page is added; lets tests see it running.
  Future<void> Function(int page)? onSafePage;

  @override
  Future<int> startSafeCopy() async {
    _requireUnlocked();
    safePages.clear();
    return safeCopy = _nextCopy++;
  }

  @override
  Future<void> addSafePage(
    int copy,
    String id,
    int page, {
    required List<PageArea> black,
    StampPicture? stamp,
  }) async {
    await onSafePage?.call(page);
    _requireUnlocked();
    if (copy != safeCopy) throw const VaultException(VaultError.locked);
    safePages.add((page: page, black: black, stamp: stamp));
  }

  @override
  Future<Uint8List> safePage(int copy, int page) async {
    if (copy != safeCopy) throw const VaultException(VaultError.locked);
    return Uint8List.fromList(thumbnail!);
  }

  @override
  void clearSafeCopy() {
    safeCopy = null;
    safePages.clear();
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
      lastChecked: old?.lastChecked,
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
  Future<void> allowBackupPassphrase(Uint8List passphrase) async {
    await verifyPassphrase(passphrase);
    _changeAllowed = false;
    _changeBackup('passphrase', passphraseOpens: true);
  }

  @override
  Future<void> forbidBackupPassphrase() async =>
      _changeBackup('passphrase', passphraseOpens: false);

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

/// A page of a copy as [FakeVaultRepository] was told to make it.
typedef SafePage = ({int page, List<PageArea> black, StampPicture? stamp});
