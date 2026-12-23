//! `vault_core`: all cryptography and encrypted storage for the vault app.
//!
//! This crate has no UI and no platform code. Platform-specific key storage
//! (Android Keystore, iOS Keychain) is reached through the bridge layer.
//!
//! Key hierarchy (see `docs/architecture.md`):
//!
//! - [`MasterKey`]: random, one per vault, wrapped three ways in a
//!   [`VaultHeader`]: by an Argon2id key from the passphrase, by the
//!   [`RecoveryPhrase`], and optionally by a [`PlatformKey`] from the app.
//! - [`FileKey`]: random, one per file, wrapped by the master key in the
//!   file header; content is encrypted in authenticated chunks ([`file`]).
//!
//! Security rules (see `CLAUDE.md`): never log plaintext, keys or file names;
//! never implement primitives here, only compose audited libraries; zeroize
//! secrets after use.

pub mod aead;
pub mod backup;
pub mod device_key;
pub mod error;
pub mod file;
pub mod kdf;
pub mod keys;
pub mod media;
pub mod recovery;
pub mod store;
pub mod strength;
pub mod vault;

pub use device_key::{DeviceKey, DeviceKeyError};
pub use error::{CoreError, Result};
pub use file::{decrypt_bytes, decrypt_file, encrypt_bytes, encrypt_file};
pub use kdf::KdfParams;
pub use keys::{FileKey, MasterKey, PlatformKey};
pub use recovery::RecoveryPhrase;
pub use store::{CreatedVault, VaultStore};
pub use vault::{NewVault, VaultHeader};

/// Version of this crate, exposed for diagnostics.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
