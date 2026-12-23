//! Error types for `vault_core`.
//!
//! Error messages must never contain plaintext, key material or file names.

use thiserror::Error;

use crate::backup::RemoteError;
use crate::device_key::DeviceKeyError;

/// Errors returned by `vault_core`.
#[derive(Debug, Error, Clone, Copy, PartialEq, Eq)]
pub enum CoreError {
    /// Encryption failed.
    #[error("encryption failed")]
    Encrypt,
    /// Decryption or authentication failed: wrong key, wrong passphrase,
    /// tampered, reordered or truncated data, or wrong associated data.
    /// Deliberately does not say which.
    #[error("decryption failed")]
    Decrypt,
    /// The data is too short or structurally invalid.
    #[error("data is malformed")]
    Malformed,
    /// The data uses a format version this build does not understand.
    #[error("unsupported format version {0}")]
    UnsupportedVersion(u8),
    /// Key derivation failed or its parameters are outside the allowed range.
    #[error("key derivation failed or parameters out of range")]
    Kdf,
    /// The passphrase is empty.
    #[error("passphrase must not be empty")]
    EmptyPassphrase,
    /// The recovery phrase is not 24 valid words with a correct checksum.
    #[error("invalid recovery phrase")]
    InvalidRecoveryPhrase,
    /// A key had the wrong length.
    #[error("invalid key length")]
    InvalidKeyLength,
    /// The vault has no platform-key slot.
    #[error("no platform key is enrolled")]
    NoPlatformSlot,
    /// The operation needs an unlocked vault.
    #[error("vault is locked")]
    Locked,
    /// No item or album with that id in the unlocked vault.
    #[error("not found")]
    NotFound,
    /// Another vault in this install already opens with that passphrase.
    #[error("passphrase already used by another vault")]
    PassphraseInUse,
    /// Too many wrong passphrases; wait before trying again (see
    /// `VaultStore::unlock_delay`).
    #[error("too many failed attempts")]
    TooManyAttempts,
    /// Changing the passphrase needs the current one first (see
    /// `VaultStore::verify_passphrase`).
    #[error("current passphrase not verified")]
    NotVerified,
    /// An argument was invalid (for example an empty name).
    #[error("invalid input")]
    InvalidInput,
    /// The backup storage failed.
    #[error("backup storage error: {0:?}")]
    Remote(RemoteError),
    /// Another backup run is active.
    #[error("a backup is already running")]
    BackupBusy,
    /// The storage holds no backup.
    #[error("no backup found")]
    BackupNotFound,
    /// Part of the vault can't be read, so it isn't backed up: that would
    /// replace the last good copy.
    #[error("vault is damaged, not backing up")]
    BackupDamaged,
    /// The backed up vault is already in this install.
    #[error("vault already exists")]
    AlreadyRestored,
    /// The device's own key, which the passphrase needs, can't be used.
    #[error("{0}")]
    DeviceKey(#[from] DeviceKeyError),
    /// Reading the input or writing the output failed.
    #[error("i/o error: {0:?}")]
    Io(std::io::ErrorKind),
}

impl From<std::io::Error> for CoreError {
    fn from(err: std::io::Error) -> Self {
        Self::Io(err.kind())
    }
}

impl From<RemoteError> for CoreError {
    fn from(err: RemoteError) -> Self {
        Self::Remote(err)
    }
}

/// Result alias for `vault_core`.
pub type Result<T> = std::result::Result<T, CoreError>;
