//! Key types of the vault key hierarchy and key wrapping.
//!
//! ```text
//! passphrase --Argon2id--> KEK ─┐
//! recovery phrase (256 bit) ────┼── each wraps a copy of ──> MasterKey ──wraps──> FileKey (one per file)
//! platform key (from app) ──────┘
//! ```
//!
//! Every key type zeroizes on drop (it holds a [`SecretKey`]) and redacts
//! its `Debug` output.

use zeroize::Zeroize;

use crate::aead::{self, SecretKey, KEY_LEN, SEALED_OVERHEAD};
use crate::error::{CoreError, Result};

/// Length of a key wrapped with [`wrap_key`].
pub(crate) const WRAPPED_KEY_LEN: usize = KEY_LEN + SEALED_OVERHEAD;

macro_rules! key_type {
    ($(#[$meta:meta])* $name:ident) => {
        $(#[$meta])*
        pub struct $name(SecretKey);

        impl $name {
            #[allow(dead_code)] // not every key type is built from a raw secret
            pub(crate) fn from_secret(key: SecretKey) -> Self {
                Self(key)
            }

            pub(crate) fn secret(&self) -> &SecretKey {
                &self.0
            }
        }

        impl core::fmt::Debug for $name {
            fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str(concat!(stringify!($name), "([REDACTED])"))
            }
        }
    };
}

key_type!(
    /// The vault master key: 256 random bits, created once per vault. Never
    /// stored in the clear; only wrapped copies live in the vault header.
    MasterKey
);

key_type!(
    /// A per-file content key: 256 random bits, wrapped by the [`MasterKey`]
    /// and stored in that file's header.
    FileKey
);

key_type!(
    /// A 256-bit key held by the platform (Android Keystore / iOS Secure
    /// Enclave, typically released after biometric authentication). The app
    /// passes it in to wrap or unwrap a copy of the master key. The core
    /// never stores it.
    PlatformKey
);

impl MasterKey {
    pub(crate) fn generate() -> Self {
        Self(SecretKey::generate())
    }
}

impl FileKey {
    pub(crate) fn generate() -> Self {
        Self(SecretKey::generate())
    }
}

impl PlatformKey {
    /// Wraps 32 bytes supplied by the app layer. The caller should zeroize
    /// its own copy.
    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(SecretKey::from_bytes(bytes))
    }

    /// Like [`PlatformKey::from_bytes`], from a slice that must be exactly
    /// 32 bytes long.
    pub fn from_slice(bytes: &[u8]) -> Result<Self> {
        let mut array: [u8; KEY_LEN] = bytes.try_into().map_err(|_| CoreError::InvalidKeyLength)?;
        let key = Self::from_bytes(array);
        array.zeroize();
        Ok(key)
    }
}

/// Encrypts `key` under `kek`, binding `aad`.
pub(crate) fn wrap_key(kek: &SecretKey, key: &SecretKey, aad: &[u8]) -> Result<Vec<u8>> {
    aead::seal(kek, key.as_bytes(), aad)
}

/// Reverses [`wrap_key`]. Fails with [`CoreError::Decrypt`] for a wrong
/// `kek`, wrong `aad` or tampered input.
pub(crate) fn unwrap_key(kek: &SecretKey, wrapped: &[u8], aad: &[u8]) -> Result<SecretKey> {
    if wrapped.len() != WRAPPED_KEY_LEN {
        return Err(CoreError::Malformed);
    }
    let plaintext = aead::open(kek, wrapped, aad)?;
    let mut array: [u8; KEY_LEN] = plaintext
        .as_slice()
        .try_into()
        .map_err(|_| CoreError::Malformed)?;
    let key = SecretKey::from_bytes(array);
    array.zeroize();
    Ok(key)
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn wrap_round_trip() {
        let kek = SecretKey::generate();
        let key = SecretKey::generate();
        let wrapped = wrap_key(&kek, &key, b"label").expect("wrap");
        assert_eq!(wrapped.len(), WRAPPED_KEY_LEN);
        let back = unwrap_key(&kek, &wrapped, b"label").expect("unwrap");
        assert_eq!(back.as_bytes(), key.as_bytes());
    }

    #[test]
    fn unwrap_rejects_wrong_kek_and_label() {
        let kek = SecretKey::generate();
        let wrapped = wrap_key(&kek, &SecretKey::generate(), b"label").expect("wrap");
        let other = SecretKey::generate();
        assert_eq!(
            unwrap_key(&other, &wrapped, b"label").unwrap_err(),
            CoreError::Decrypt
        );
        assert_eq!(
            unwrap_key(&kek, &wrapped, b"other").unwrap_err(),
            CoreError::Decrypt
        );
        assert_eq!(
            unwrap_key(&kek, &wrapped[1..], b"label").unwrap_err(),
            CoreError::Malformed
        );
    }

    #[test]
    fn platform_key_from_slice_checks_length() {
        assert!(PlatformKey::from_slice(&[1u8; 32]).is_ok());
        assert_eq!(
            PlatformKey::from_slice(&[1u8; 31]).unwrap_err(),
            CoreError::InvalidKeyLength
        );
        assert_eq!(
            PlatformKey::from_slice(&[1u8; 33]).unwrap_err(),
            CoreError::InvalidKeyLength
        );
    }

    #[test]
    fn debug_is_redacted() {
        assert_eq!(
            format!("{:?}", MasterKey::generate()),
            "MasterKey([REDACTED])"
        );
        assert_eq!(format!("{:?}", FileKey::generate()), "FileKey([REDACTED])");
        assert_eq!(
            format!("{:?}", PlatformKey::from_bytes([9; 32])),
            "PlatformKey([REDACTED])"
        );
    }
}
