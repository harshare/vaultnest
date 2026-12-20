//! Error types for `vault_core`.
//!
//! Error messages must never contain plaintext, key material or file names.

use thiserror::Error;

/// Errors returned by `vault_core`.
#[derive(Debug, Error, PartialEq, Eq)]
pub enum CoreError {
    /// Encryption failed.
    #[error("encryption failed")]
    Encrypt,
    /// Decryption or authentication failed (wrong key, tampered data, or wrong
    /// associated data). Deliberately does not say which.
    #[error("decryption failed")]
    Decrypt,
    /// The sealed data is too short or has an unknown format version.
    #[error("sealed data is malformed")]
    Malformed,
}

/// Result alias for `vault_core`.
pub type Result<T> = std::result::Result<T, CoreError>;
