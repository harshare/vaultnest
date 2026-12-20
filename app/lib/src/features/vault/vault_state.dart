import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/vault/vault_repository.dart';

/// Where the vault is in its lifecycle.
enum VaultState {
  /// No vault exists yet: show the create screen.
  noVault,

  /// A vault exists and none is unlocked.
  locked,

  /// A create or unlock is running (key derivation takes about a second).
  unlocking,

  /// A vault is unlocked.
  unlocked,
}

/// Vault errors are not transient; never retry them automatically.
Duration? noRetry(int retryCount, Object error) => null;

/// Vault lifecycle state. Loading while the store opens; an error means the
/// store could not be opened.
final vaultStateProvider =
    AsyncNotifierProvider<VaultStateNotifier, VaultState>(
  VaultStateNotifier.new,
  retry: noRetry,
);

/// The recovery phrase of a vault created in this session, until the user
/// confirms they wrote it down. `null` otherwise. Memory only.
final pendingRecoveryPhraseProvider =
    NotifierProvider<PendingRecoveryPhrase, List<String>?>(
  PendingRecoveryPhrase.new,
);

/// Holds the recovery phrase between creating a vault and the user
/// confirming it.
class PendingRecoveryPhrase extends Notifier<List<String>?> {
  @override
  List<String>? build() => null;

  /// Shows [words] on the recovery screen.
  // A method, not a setter, to pair with [dismiss].
  // ignore: use_setters_to_change_properties
  void show(List<String> words) => state = words;

  /// Called once the user has written the phrase down.
  void dismiss() => state = null;
}

/// Opens the store and tracks whether a vault is locked or unlocked.
class VaultStateNotifier extends AsyncNotifier<VaultState> {
  int _autoLockSuspensions = 0;

  /// Bumped by every lock so that an unlock finishing afterwards does not
  /// mark the (now locked) vault as unlocked.
  int _lockGeneration = 0;

  VaultRepository get _repo => ref.read(vaultRepositoryProvider);

  @override
  Future<VaultState> build() async {
    await _repo.open();
    return await _repo.vaultCount() == 0
        ? VaultState.noVault
        : VaultState.locked;
  }

  /// Creates a vault and unlocks it. Its recovery phrase goes to
  /// [pendingRecoveryPhraseProvider]. Throws [VaultError] on failure.
  Future<void> create(String passphrase) async {
    final previous = state.value ?? VaultState.noVault;
    final generation = _lockGeneration;
    state = const AsyncData(VaultState.unlocking);
    try {
      final words = await _repo.createVault(passphrase);
      if (generation != _lockGeneration) return;
      ref.read(pendingRecoveryPhraseProvider.notifier).show(words);
      state = const AsyncData(VaultState.unlocked);
    } catch (_) {
      state = AsyncData(previous);
      rethrow;
    }
  }

  /// Unlocks the vault [passphrase] opens. Throws [VaultError] (for example
  /// [VaultError.wrongPassphrase]) on failure.
  Future<void> unlock(String passphrase) async {
    final generation = _lockGeneration;
    state = const AsyncData(VaultState.unlocking);
    try {
      await _repo.unlock(passphrase);
      if (generation != _lockGeneration) return;
      state = const AsyncData(VaultState.unlocked);
    } catch (_) {
      state = const AsyncData(VaultState.locked);
      rethrow;
    }
  }

  /// Locks now: zeroizes keys in Rust, drops decrypted images from Flutter's
  /// in-memory image cache, and sends the UI back to the unlock screen.
  void lock() {
    _lockGeneration++;
    _repo.lock();
    PaintingBinding.instance.imageCache
      ..clear()
      ..clearLiveImages();
    ref.read(pendingRecoveryPhraseProvider.notifier).dismiss();
    if (state.value case VaultState.unlocked || VaultState.unlocking) {
      state = const AsyncData(VaultState.locked);
    }
  }

  /// Re-reads the lock state from Rust, for example after native code
  /// unlocked the vault with a platform key.
  void refresh() {
    if (_repo.isUnlocked()) {
      state = const AsyncData(VaultState.unlocked);
    } else if (state.value == VaultState.unlocked) {
      state = const AsyncData(VaultState.locked);
    }
  }

  /// Whether background auto-lock should be skipped right now, because the
  /// app sent the user to a system screen (such as the photo picker) that
  /// returns to the open vault.
  bool get autoLockSuspended => _autoLockSuspensions > 0;

  /// Runs [action] with [autoLockSuspended] set.
  Future<T> runWithoutAutoLock<T>(Future<T> Function() action) async {
    _autoLockSuspensions++;
    try {
      return await action();
    } finally {
      _autoLockSuspensions--;
    }
  }
}
