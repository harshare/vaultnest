import 'package:vault/src/rust/api/vault.dart';

/// Text for a failed vault operation. Never says which secret was wrong.
String vaultErrorMessage(VaultError error) => switch (error) {
      VaultError.wrongSecretOrCorrupted => 'Wrong PIN, pattern or passphrase.',
      VaultError.invalidRecoveryPhrase =>
        // Words that aren't on the list are named before it gets this far.
        'All 24 are words we use, but together they are not a recovery '
            'phrase. One may be a different word than on your paper, or two '
            'may be swapped.',
      VaultError.emptyPassphrase => 'Enter your PIN, pattern or passphrase.',
      VaultError.passphraseInUse =>
        'Choose a different PIN, pattern or passphrase.',
      VaultError.tooManyAttempts => 'Too many wrong attempts.',
      VaultError.deviceKeyLost =>
        "This phone's security key is gone, so your PIN can't work any more. "
            'Unlock with your 24 recovery words, then choose a new PIN.',
      VaultError.deviceKeyUnavailable =>
        "This phone's security chip didn't answer. Try again, or restart the "
            'phone.',
      VaultError.locked => 'The vault locked. Unlock it and try again.',
      VaultError.storage => "Couldn't read or write the vault's storage.",
      VaultError.backupDamaged =>
        "Some items in the vault can't be read, so it wasn't backed up.",
      VaultError.alreadyRestored => 'That vault is already on this phone.',
      _ => 'Something went wrong. Try again.',
    };
