import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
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

/// How long going to the background waits for a capture to be saved before
/// it locks anyway.
const kFinishBeforeLock = Duration(seconds: 3);

/// How long a system screen (picker, permission question, sign-in) may keep
/// the vault from locking. Android doesn't say whether the user is still on
/// that screen or has left for another app.
const kAwayLimit = Duration(minutes: 2);

/// One running [VaultController.whileAway].
class _Away {
  _Away(this.start);

  final DateTime start;

  /// The lock that ended it, if it went on for too long.
  Future<void>? lock;
}

class _Signal extends ChangeNotifier {
  void notify() => notifyListeners();
}

class VaultController extends Notifier<VaultState> {
  final Set<_Away> _away = {};
  int _idleLockHolds = 0;
  final Set<Future<void> Function()> _unfinished = {};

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

  /// Lets the current [secret] open the open vault's backup too. Throws
  /// [VaultException].
  Future<void> allowBackupSecret(String secret) =>
      _repository.allowBackupPassphrase(_bytes(secret));

  /// Creates a decoy for the open vault and returns its 24 recovery words
  /// (show once). Needs [verifySecret] first. Throws [VaultException].
  Future<String> createDecoy(String secret) =>
      _repository.createDecoy(_bytes(secret));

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

  /// Opens the vault of a downloaded backup. With [byRecoveryPhrase], the
  /// user then has to choose a new PIN, pattern or passphrase.
  Future<void> finishRestore({
    required bool withoutDamaged,
    required bool byRecoveryPhrase,
  }) async {
    await _unlockWith(
      () => _repository.finishRestore(withoutDamaged: withoutDamaged),
      usedRecoveryPhrase: byRecoveryPhrase,
    );
    ref.invalidate(vaultExistsProvider);
  }

  /// Finds the fetched backup that [passphrase] opens. Throws
  /// [VaultException].
  Future<BackupSummary> openBackup(String passphrase) =>
      _repository.openBackup(_bytes(passphrase));

  /// Locks the vault. Running imports, exports and playback stop.
  Future<void> lock() => _lock(inFront: true);

  /// Whether the last lock happened while the app was in front of the user,
  /// by hand or after a minute untouched.
  bool get lockedInFront => _lockedInFront;
  bool _lockedInFront = false;

  Future<void> _lock({required bool inFront}) async {
    _lockedInFront = inFront;
    _locks++;
    await _repository.lock();
    state = const VaultLocked();
  }

  /// Locks because the app went to the background: at once, unless the camera
  /// is in the middle of a capture. That is completed first, for at most
  /// [kFinishBeforeLock], because it exists nowhere else.
  Future<void> lockInBackground() async {
    if (_unfinished.isNotEmpty) {
      try {
        await Future.wait([for (final finish in _unfinished) finish()])
            .timeout(kFinishBeforeLock);
      } on Object {
        // Lost, or too slow. Locking matters more.
      }
    }
    await _lock(inFront: false);
  }

  /// Makes [lockInBackground] run [finish] first, until the returned
  /// function is called.
  VoidCallback finishBeforeLock(Future<void> Function() finish) {
    _unfinished.add(finish);
    return () => _unfinished.remove(finish);
  }

  /// Re-reads the lock state from Rust after biometric unlock, which runs
  /// in Kotlin and Rust and never passes the key through Dart.
  Future<void> refreshAfterBiometricUnlock() => _unlockWith(
        () async =>
            _repository.currentVaultId ??
            (throw const VaultException(VaultError.locked)),
      );

  /// Whether auto-lock on background is currently suspended.
  bool get autoLockSuspended => _away.isNotEmpty;

  /// Locks after [kAwayLimit]. Set by `VaultLifecycleGuard`, so that it does
  /// the same as when the app goes to the background.
  Future<void> Function()? onAwayTooLong;

  /// The wall clock: timers stand still while the phone sleeps.
  @visibleForTesting
  DateTime Function() now = DateTime.now;

  /// Runs [action] (e.g. a system file picker or camera, which send the app
  /// to the background) without auto-locking meanwhile, for at most
  /// [kAwayLimit]. After that the vault locks even if [action] still runs.
  ///
  /// If it locked, this returns only once the vault's screens are gone, so
  /// checking `context.mounted` afterwards is enough.
  Future<T> whileAway<T>(Future<T> Function() action) async {
    final away = _Away(now());
    _away.add(away);
    final timer = Timer(kAwayLimit, () => unawaited(_endAway(away)));
    try {
      return await action();
    } finally {
      timer.cancel();
      // Also when the phone slept through the timer.
      await lockIfAwayTooLong();
      if (_away.remove(away)) {
        _idleLockResumed.notify();
      } else {
        await away.lock;
        // One frame to show the lock screen, one to dispose of the others.
        await SchedulerBinding.instance.endOfFrame;
        await SchedulerBinding.instance.endOfFrame;
      }
    }
  }

  /// Locks if a [whileAway] has passed its limit without its timer firing,
  /// because Android had stopped the app. Called on return to the app.
  Future<void> lockIfAwayTooLong() async {
    final time = now();
    for (final away in _away.toList()) {
      if (time.difference(away.start) >= kAwayLimit) await _endAway(away);
    }
  }

  Future<void> _endAway(_Away away) async {
    if (!_away.remove(away) || autoLockSuspended) return;
    await (away.lock = (onAwayTooLong ?? lock)());
  }

  /// Whether the idle lock should wait: while away, and while something runs
  /// that the user watches without touching the screen.
  bool get idleLockSuspended => autoLockSuspended || _idleLockHolds > 0;

  /// Tells the idle lock to start its time over, because something it waited
  /// for has ended. Otherwise it could lock moments after a picker closed.
  Listenable get idleLockResumed => _idleLockResumed;
  final _idleLockResumed = _Signal();

  /// Makes the idle lock wait until the returned function is called. Going
  /// to the background still locks.
  VoidCallback holdIdleLock() {
    _idleLockHolds++;
    var held = true;
    return () {
      if (!held) return;
      held = false;
      _idleLockHolds--;
      _idleLockResumed.notify();
    };
  }

  /// Runs [action] (e.g. a long import) without the idle lock.
  Future<T> whileBusy<T>(Future<T> Function() action) async {
    final release = holdIdleLock();
    try {
      return await action();
    } finally {
      release();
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
