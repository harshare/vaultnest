import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show FutureProviderFamily;
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_repository.dart';
import 'package:vault/src/vault/vault_state.dart';

/// The repository. Overridden in `main` with the real one, and in tests
/// with a fake.
final vaultRepositoryProvider = Provider<VaultRepository>(
  (ref) => throw UnimplementedError('Override vaultRepositoryProvider'),
);

/// Whether this install has a vault yet: the app shows "create" when not.
/// Invalidate after creating one.
final FutureProvider<bool> vaultExistsProvider = FutureProvider<bool>(
  (ref) async => await ref.watch(vaultRepositoryProvider).vaultCount() > 0,
  retry: (retryCount, error) => null,
);

/// Current lock state and the actions that change it.
final vaultControllerProvider = NotifierProvider<VaultController, VaultState>(
  VaultController.new,
);

/// Items in the open vault, newest first. Empty while locked; recomputed
/// on every lock-state change, so nothing survives a lock.
final FutureProvider<List<VaultItem>> vaultItemsProvider =
    FutureProvider.autoDispose<List<VaultItem>>((
  ref,
) async {
  final state = ref.watch(vaultControllerProvider);
  if (state is! VaultUnlocked) return const [];
  return await ref.watch(vaultRepositoryProvider).list();
});

/// Decrypted thumbnail for an item, held only while something displays it
/// and dropped on lock.
final FutureProviderFamily<Uint8List?, String> vaultThumbnailProvider =
    FutureProvider.autoDispose.family<Uint8List?, String>((ref, id) async {
  final state = ref.watch(vaultControllerProvider);
  if (state is! VaultUnlocked) return null;
  return await ref.watch(vaultRepositoryProvider).readThumbnail(id);
});

/// Decrypted content for an image item, held only while displayed and
/// dropped on lock. In memory only; never written to disk.
final FutureProviderFamily<Uint8List?, String> vaultImageBytesProvider =
    FutureProvider.autoDispose.family<Uint8List?, String>((ref, id) async {
  final state = ref.watch(vaultControllerProvider);
  if (state is! VaultUnlocked) return null;
  return await ref.watch(vaultRepositoryProvider).readBytes(id);
});

class VaultController extends Notifier<VaultState> {
  int _autoLockSuspensions = 0;

  /// Bumped by every [lock], so an unlock that was running when the vault
  /// was told to lock (app sent to the background) doesn't stay open.
  int _locks = 0;

  @override
  VaultState build() => const VaultLocked();

  VaultRepository get _repository => ref.read(vaultRepositoryProvider);

  /// Creates a vault and unlocks it. [onCreated] gets its 24 recovery words
  /// (show once) before the state becomes [VaultUnlocked].
  Future<void> createAndUnlock(
    String secret, {
    required void Function(String recoveryWords) onCreated,
  }) =>
      _unlockWith(() async {
        final created = await _repository.createVault(_bytes(secret));
        onCreated(created.recoveryWords);
        return await _repository.unlock(_bytes(secret));
      });

  /// Checks the open vault's current PIN, pattern or passphrase. Needed
  /// before [changeSecret]. Throws [VaultException].
  Future<void> verifySecret(String secret) =>
      _repository.verifyPassphrase(_bytes(secret));

  /// Replaces the open vault's PIN, pattern or passphrase. Throws
  /// [VaultException].
  Future<void> changeSecret(String secret) =>
      _repository.changePassphrase(_bytes(secret));

  /// Unlocks. Ends in [VaultUnlocked], or [VaultLocked] with an error.
  Future<void> unlock(String passphrase) =>
      _unlockWith(() => _repository.unlock(_bytes(passphrase)));

  /// Unlocks with the recovery phrase.
  Future<void> unlockWithRecoveryPhrase(String words) => _unlockWith(
        () async {
          final id = await _repository.unlockWithRecoveryPhrase(words);
          // Typing all 24 words proves they were written down.
          await _repository.confirmRecoveryPhrase();
          return id;
        },
        usedRecoveryPhrase: true,
      );

  /// Locks the vault and wipes plaintext playback files.
  Future<void> lock() async {
    _locks++;
    await _repository.lock();
    state = const VaultLocked();
  }

  /// Re-reads the lock state from Rust after biometric unlock, which runs
  /// in Kotlin and Rust and never passes the key through Dart.
  Future<void> refreshAfterBiometricUnlock() => _unlockWith(
        () async =>
            _repository.currentVaultId ??
            (throw const VaultException(VaultError.locked)),
      );

  /// Whether auto-lock on background is currently suspended.
  bool get autoLockSuspended => _autoLockSuspensions > 0;

  /// Runs [action] (e.g. a system file picker or camera, which send the app
  /// to the background) without auto-locking meanwhile.
  Future<T> whileAway<T>(Future<T> Function() action) async {
    _autoLockSuspensions++;
    try {
      return await action();
    } finally {
      _autoLockSuspensions--;
    }
  }

  Future<void> _unlockWith(
    Future<String> Function() attempt, {
    bool usedRecoveryPhrase = false,
  }) async {
    if (state is VaultUnlocking) return;
    final locks = _locks;
    state = const VaultUnlocking();
    VaultState result;
    try {
      result = VaultUnlocked(
        await attempt(),
        usedRecoveryPhrase: usedRecoveryPhrase,
        recoveryConfirmed: await _repository.recoveryPhraseConfirmed(),
        failedAttempts: await _repository.failedAttemptsBeforeUnlock(),
      );
    } on VaultException catch (error) {
      result = VaultLocked(error: error.code);
    }
    if (locks != _locks) {
      await _repository.lock();
      result = const VaultLocked();
    } else if (result is VaultLocked && _repository.isUnlocked) {
      // Opened, but its state couldn't be read: don't leave it open.
      await _repository.lock();
    }
    state = result;
  }

  /// UTF-8 bytes of a passphrase. The repository zeroes them after use.
  /// (The Dart `String` from a text field is immutable and cannot be
  /// cleared; it is left to the garbage collector.)
  static Uint8List _bytes(String passphrase) =>
      Uint8List.fromList(utf8.encode(passphrase));
}
