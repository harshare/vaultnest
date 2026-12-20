//! `vault_core`: all cryptography and encrypted storage for the vault app.
//!
//! This crate has no UI and no platform code. Platform-specific key storage
//! (Android Keystore, iOS Keychain) is reached through the bridge layer.
//!
//! Security rules (see `CLAUDE.md`): never log plaintext, keys or file names;
//! never implement primitives here, only compose audited libraries; zeroize
//! secrets after use.

pub mod aead;
pub mod error;

pub use error::{CoreError, Result};

/// Version of this crate, exposed for diagnostics.
pub const VERSION: &str = env!("CARGO_PKG_VERSION");
