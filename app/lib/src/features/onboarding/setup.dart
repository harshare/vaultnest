import 'dart:math';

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
  const SetupShowPhrase(this.words);

  final List<String> words;
}

/// Ask for a few of the words, to check they were written down.
final class SetupConfirmPhrase extends SetupStep {
  const SetupConfirmPhrase(this.words, this.positions);

  final List<String> words;

  /// Indexes into [words] to ask for, ascending.
  final List<int> positions;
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

/// How many words the user has to type back.
const confirmWordCount = 3;

/// Picks which words to ask for. Overridden in tests.
final confirmPositionsProvider = Provider<List<int> Function(int wordCount)>(
  (ref) => (wordCount) {
    final all = List.generate(wordCount, (i) => i)..shuffle(Random.secure());
    return all.take(confirmWordCount).toList()..sort();
  },
);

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

  /// Replaces the lost recovery phrase and shows the new one. Throws
  /// `VaultException` on failure.
  Future<void> renewPhrase() async {
    final words = await ref.read(vaultRepositoryProvider).renewRecoveryPhrase();
    _advance(
      from: const SetupInterrupted(),
      to: SetupShowPhrase(words.split(' ')),
    );
  }

  /// The user says the words are written down: ask for some of them.
  void askForWords() {
    if (state case SetupShowPhrase(:final words)) {
      state = SetupConfirmPhrase(
        words,
        ref.read(confirmPositionsProvider)(words.length),
      );
    }
  }

  /// Back from the question to the full phrase.
  void showWordsAgain() {
    if (state case SetupConfirmPhrase(:final words)) {
      state = SetupShowPhrase(words);
    }
  }

  /// Checks [answers] against the asked-for words. Moves on and returns
  /// true if all match. Throws `VaultException` if that can't be saved.
  Future<bool> confirmWords(List<String> answers) async {
    final step = state;
    if (step is! SetupConfirmPhrase) return false;
    for (final (i, position) in step.positions.indexed) {
      if (answers[i].trim().toLowerCase() != step.words[position]) return false;
    }
    await ref.read(vaultRepositoryProvider).confirmRecoveryPhrase();
    final offerBiometrics = await _canOfferBiometrics();
    _advance(
      from: step,
      to: offerBiometrics ? const SetupBiometrics() : const SetupBackup(),
    );
    return true;
  }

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
