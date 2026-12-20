// The real bridge throws VaultError enum values too.
// ignore_for_file: only_throw_errors

import 'dart:typed_data';

import 'package:vault/src/features/vault/photo_picker.dart';
import 'package:vault/src/features/vault/vault_repository.dart';

/// A valid 1x1 PNG, so `Image.memory` can decode it in tests.
final Uint8List tinyPng = Uint8List.fromList(const [
  0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0x00, 0x00, 0x00, 0x0D, //
  0x49, 0x48, 0x44, 0x52, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
  0x08, 0x02, 0x00, 0x00, 0x00, 0x90, 0x77, 0x53, 0xDE, 0x00, 0x00, 0x00,
  0x0C, 0x49, 0x44, 0x41, 0x54, 0x78, 0x9C, 0x63, 0x70, 0x68, 0x38, 0x00,
  0x00, 0x02, 0x84, 0x01, 0x81, 0x26, 0x97, 0xA7, 0x2B, 0x00, 0x00, 0x00,
  0x00, 0x49, 0x45, 0x4E, 0x44, 0xAE, 0x42, 0x60, 0x82,
]);

const fakeRecoveryWords = [
  'abandon', 'ability', 'able', 'about', 'above', 'absent', //
  'absorb', 'abstract', 'absurd', 'abuse', 'access', 'accident',
  'account', 'accuse', 'achieve', 'acid', 'acoustic', 'acquire',
  'across', 'act', 'action', 'actor', 'actress', 'actual',
];

/// In-memory stand-in for the Rust vault, with the same rules for
/// passphrases and locking.
class FakeVaultRepository implements VaultRepository {
  FakeVaultRepository({this.passphrase});

  /// The existing vault's passphrase, or `null` for a fresh install.
  String? passphrase;
  bool unlocked = false;
  int lockCalls = 0;
  final Map<String, Uint8List> items = {};
  final List<String> importedNames = [];

  void _requireUnlocked() {
    if (!unlocked) throw VaultError.locked;
  }

  @override
  Future<void> open() async {}

  @override
  Future<int> vaultCount() async => passphrase == null ? 0 : 1;

  @override
  Future<List<String>> createVault(String passphrase) async {
    if (passphrase.isEmpty) throw VaultError.emptyPassphrase;
    if (passphrase == this.passphrase) throw VaultError.passphraseInUse;
    this.passphrase = passphrase;
    unlocked = true;
    return fakeRecoveryWords;
  }

  @override
  Future<void> unlock(String passphrase) async {
    if (passphrase.isEmpty) throw VaultError.emptyPassphrase;
    if (passphrase != this.passphrase) throw VaultError.wrongPassphrase;
    unlocked = true;
  }

  @override
  void lock() {
    lockCalls++;
    unlocked = false;
  }

  @override
  bool isUnlocked() => unlocked;

  @override
  Future<String> importPhoto({
    required String name,
    required Uint8List bytes,
    int? createdAt,
  }) async {
    _requireUnlocked();
    final id = items.length.toRadixString(16).padLeft(32, '0');
    items[id] = Uint8List.fromList(bytes);
    importedNames.add(name);
    return id;
  }

  @override
  Future<List<PhotoSummary>> listPhotos() async {
    _requireUnlocked();
    return [
      for (final id in items.keys.toList().reversed)
        PhotoSummary(id: id, createdAt: 0, hasThumbnail: true),
    ];
  }

  @override
  Future<Uint8List?> readThumbnail(String id) async {
    _requireUnlocked();
    if (!items.containsKey(id)) throw VaultError.notFound;
    return tinyPng;
  }

  @override
  Future<Uint8List> readItem(String id) async {
    _requireUnlocked();
    return items[id] ?? (throw VaultError.notFound);
  }
}

/// Returns queued photos (or `null` for a cancelled pick) in order.
class FakePhotoPicker implements PhotoPicker {
  final List<PickedPhoto?> queue = [];
  bool? autoLockSuspendedDuringPick;
  bool Function()? autoLockSuspended;

  @override
  Future<PickedPhoto?> pickPhoto() async {
    autoLockSuspendedDuringPick = autoLockSuspended?.call();
    return queue.isEmpty ? null : queue.removeAt(0);
  }
}
