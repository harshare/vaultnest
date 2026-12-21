import 'package:vault/src/rust/api/vault.dart';

/// Lock state of the vault, as the UI sees it.
sealed class VaultState {
  const VaultState();
}

/// No vault is open. [error] is set after a failed unlock attempt.
final class VaultLocked extends VaultState {
  const VaultLocked({this.error});

  final VaultError? error;
}

/// Key derivation is running (Argon2id, roughly 0.3–1 s on a phone).
final class VaultUnlocking extends VaultState {
  const VaultUnlocking();
}

/// A vault is open.
final class VaultUnlocked extends VaultState {
  const VaultUnlocked(
    this.vaultId, {
    this.recoveryConfirmed = true,
    this.usedRecoveryPhrase = false,
    this.failedAttempts = 0,
  });

  final String vaultId;

  /// Whether the user has confirmed writing down the recovery phrase.
  final bool recoveryConfirmed;

  /// Opened with the recovery phrase, so the PIN, pattern or passphrase
  /// is lost.
  final bool usedRecoveryPhrase;

  /// Wrong PINs or passphrases entered since the previous unlock.
  final int failedAttempts;
}
