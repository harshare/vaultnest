import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/reminders/reminder_service.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';
import 'package:vault/src/vault/vault_state.dart';

/// What the user still has to do before reaching the open vault.
sealed class SetupStep {
  const SetupStep();
}

/// Unlocked with the recovery phrase: choose a new PIN, pattern or passphrase.
final class SetupNewSecret extends SetupStep {
  const SetupNewSecret();
}

/// The vault locked before the recovery phrase was confirmed, so its words
/// are gone. The user gets a new phrase.
final class SetupInterrupted extends SetupStep {
  const SetupInterrupted();
}

/// Show the recovery phrase.
final class SetupShowPhrase extends SetupStep {
  const SetupShowPhrase(this.words, {this.typed = '', this.replacing = false});

  final List<String> words;

  /// What the user has typed back so far, to go on with after another look.
  final String typed;

  /// Whether the words are to replace ones that still work, so the user can
  /// stop here and keep those.
  final bool replacing;
}

/// Ask for all the words, to check they were written down.
final class SetupConfirmPhrase extends SetupStep {
  const SetupConfirmPhrase(
    this.words, {
    this.typed = '',
    this.replacing = false,
  });

  final List<String> words;
  final String typed;
  final bool replacing;
}

/// The new recovery phrase has replaced the old one.
final class SetupPhraseReplaced extends SetupStep {
  const SetupPhraseReplaced();
}

/// Show the recovery phrase of a decoy that was just made.
final class SetupDecoyPhrase extends SetupStep {
  const SetupDecoyPhrase(this.words);

  final List<String> words;
}

/// Offer biometric unlock.
final class SetupBiometrics extends SetupStep {
  const SetupBiometrics();
}

/// Offer encrypted backup.
final class SetupBackup extends SetupStep {
  const SetupBackup();
}

/// The current setup step, or `null` when there is nothing left to do. The
/// router shows `/setup` while it is set. Cleared on lock, which also drops
/// the recovery words it holds.
final NotifierProvider<SetupController, SetupStep?> setupProvider =
    NotifierProvider<SetupController, SetupStep?>(SetupController.new);

/// Walks through the steps after a vault is created or recovered.
class SetupController extends Notifier<SetupStep?> {
  List<String>? _createdWords;

  @override
  SetupStep? build() {
    ref.listen(vaultControllerProvider, (previous, next) {
      if (next is! VaultUnlocked) {
        state = null;
      } else if (previous is! VaultUnlocked) {
        state = _firstStep(next);
      }
    });
    return null;
  }

  SetupStep? _firstStep(VaultUnlocked vault) {
    final words = _createdWords;
    _createdWords = null;
    if (vault.usedRecoveryPhrase) return const SetupNewSecret();
    if (vault.recoveryConfirmed) return null;
    return words == null ? const SetupInterrupted() : SetupShowPhrase(words);
  }

  /// Creates and unlocks the first vault, then shows its recovery phrase.
  /// Failures end up in [VaultLocked.error].
  Future<void> createVault(String secret) async {
    await ref.read(vaultControllerProvider.notifier).createAndUnlock(
          secret,
          onCreated: (words) => _createdWords = words.split(' '),
        );
    _createdWords = null;
    ref.invalidate(vaultExistsProvider);
  }

  /// Makes a decoy for the open vault and shows its recovery phrase. Throws
  /// `VaultException` on failure.
  Future<void> createDecoy(String secret) async {
    final vault = ref.read(vaultControllerProvider);
    final repository = ref.read(vaultRepositoryProvider);
    final biometrics = ref.read(biometricUnlockProvider);
    final reminders = ref.read(reminderServiceProvider);
    final hadBiometrics = await repository.hasPlatformKey();
    // From now on only the decoy may have reminders, so what is planned or
    // showing for this vault has to go. First, in case the app stops halfway:
    // a vault with a decoy never touches them again.
    await reminders.clear();
    final String words;
    try {
      words =
          await ref.read(vaultControllerProvider.notifier).createDecoy(secret);
    } on VaultException {
      ref.invalidate(reminderSyncProvider);
      rethrow;
    }
    // Rust turned them off. Again, in case a document changed meanwhile.
    ref.invalidate(expirySettingsProvider);
    await reminders.clear();
    // Rust removed it from this vault. Now the phone's key can go as well.
    if (hadBiometrics) await biometrics.disable();
    // Unless it locked meanwhile.
    if (identical(ref.read(vaultControllerProvider), vault)) {
      state = SetupDecoyPhrase(words.split(' '));
    }
  }

  /// The decoy's words are written down, or not wanted.
  void decoyPhraseDone() =>
      _advance(from: const SetupDecoyPhrase([]), to: null);

  /// Sets the new PIN, pattern or passphrase after a recovery. Throws
  /// `VaultException` on failure.
  Future<void> setNewSecret(String secret) async {
    await ref.read(vaultControllerProvider.notifier).changeSecret(secret);
    _advance(from: const SetupNewSecret(), to: null);
  }

  /// Makes a new recovery phrase for the lost one and shows it. Throws
  /// `VaultException` on failure.
  Future<void> renewPhrase() async {
    final words = await ref.read(vaultRepositoryProvider).renewRecoveryPhrase();
    _advance(
      from: const SetupInterrupted(),
      to: SetupShowPhrase(words.split(' ')),
    );
  }

  /// Makes new words for the open vault and shows them. The old ones work
  /// until [confirmWords]. Needs `VaultController.verifySecret` first. Throws
  /// `VaultException` on failure.
  Future<void> replacePhrase() async {
    final vault = ref.read(vaultControllerProvider);
    final words = await ref.read(vaultRepositoryProvider).renewRecoveryPhrase();
    // Unless it locked meanwhile.
    if (identical(ref.read(vaultControllerProvider), vault)) {
      state = SetupShowPhrase(words.split(' '), replacing: true);
    }
  }

  /// Stops that: the old words stay.
  Future<void> keepOldPhrase() async {
    final replacing = switch (state) {
      SetupShowPhrase(:final replacing) => replacing,
      SetupConfirmPhrase(:final replacing) => replacing,
      _ => false,
    };
    if (!replacing) return;
    state = null;
    try {
      await ref.read(vaultRepositoryProvider).cancelRecoveryPhrase();
    } on VaultException {
      // Locked, which forgets them as well.
    }
  }

  /// The user says the words are written down: ask for them.
  void askForWords() {
    if (state
        case SetupShowPhrase(:final words, :final typed, :final replacing)) {
      state = SetupConfirmPhrase(words, typed: typed, replacing: replacing);
    }
  }

  /// Back from the question to the full phrase. Keeps what was [typed].
  void showWordsAgain(String typed) {
    if (state case SetupConfirmPhrase(:final words, :final replacing)) {
      state = SetupShowPhrase(words, typed: typed, replacing: replacing);
    }
  }

  /// Compares [answers] with the phrase and returns the positions that are
  /// wrong, counted from 0. Moves on if there are none. Throws
  /// `VaultException` if that can't be saved.
  Future<List<int>> confirmWords(List<String> answers) async {
    final step = state;
    if (step is! SetupConfirmPhrase) return const [];
    final wrong = [
      for (final (i, word) in step.words.indexed)
        if (i >= answers.length || answers[i] != word) i,
    ];
    if (wrong.isNotEmpty) return wrong;
    await ref.read(vaultRepositoryProvider).confirmRecoveryPhrase();
    final SetupStep next;
    if (step.replacing) {
      next = const SetupPhraseReplaced();
    } else if (await _canOfferBiometrics()) {
      next = const SetupBiometrics();
    } else {
      next = const SetupBackup();
    }
    _advance(from: step, to: next);
    return const [];
  }

  /// The user has read that the new words work now.
  void phraseReplacedDone() =>
      _advance(from: const SetupPhraseReplaced(), to: null);

  /// Biometrics turned on, or "Not now".
  void biometricsDone() =>
      _advance(from: const SetupBiometrics(), to: const SetupBackup());

  /// Last step done: open the vault.
  void finish() => _advance(from: const SetupBackup(), to: null);

  Future<bool> _canOfferBiometrics() async =>
      await ref.read(biometricUnlockProvider).availability() ==
      BiometricAvailability.available;

  /// Moves on unless the vault locked (or the step changed) meanwhile.
  void _advance({required SetupStep from, required SetupStep? to}) {
    if (state.runtimeType == from.runtimeType) state = to;
  }
}
