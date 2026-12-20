//! Authenticated encryption for vault items.
//!
//! Uses XChaCha20-Poly1305 from the RustCrypto `chacha20poly1305` crate. The
//! 192-bit nonce is random per message, so nonce reuse is not a practical risk.
//!
//! Sealed format, version 1 (see `docs/architecture.md`):
//!
//! ```text
//! version (1 byte = 0x01) || nonce (24 bytes) || ciphertext || tag (16 bytes)
//! ```
//!
//! The version byte is bound into the associated data, so it cannot be
//! changed without failing authentication.

use chacha20poly1305::aead::{Aead, KeyInit, Payload};
use chacha20poly1305::{XChaCha20Poly1305, XNonce};
use rand_core::{OsRng, RngCore};
use zeroize::{Zeroize, ZeroizeOnDrop, Zeroizing};

use crate::error::{CoreError, Result};

/// Key length in bytes.
pub const KEY_LEN: usize = 32;
/// Nonce length in bytes.
pub const NONCE_LEN: usize = 24;
/// Authentication tag length in bytes.
pub const TAG_LEN: usize = 16;
/// Current sealed format version.
pub const FORMAT_VERSION: u8 = 1;

const HEADER_LEN: usize = 1 + NONCE_LEN;
/// Bytes added by [`seal`]: version, nonce and tag.
pub(crate) const SEALED_OVERHEAD: usize = HEADER_LEN + TAG_LEN;

/// Fills an array from the OS CSPRNG.
pub(crate) fn random_array<const N: usize>() -> [u8; N] {
    let mut out = [0u8; N];
    OsRng.fill_bytes(&mut out);
    out
}

/// A 256-bit symmetric key. Zeroized on drop; `Debug` never prints the bytes.
#[derive(Zeroize, ZeroizeOnDrop)]
pub struct SecretKey([u8; KEY_LEN]);

impl SecretKey {
    /// Generates a new random key from the OS CSPRNG.
    pub fn generate() -> Self {
        let mut bytes = random_array::<KEY_LEN>();
        let key = Self(bytes);
        bytes.zeroize();
        key
    }

    /// Wraps existing key bytes. The caller should zeroize its copy.
    pub fn from_bytes(bytes: [u8; KEY_LEN]) -> Self {
        Self(bytes)
    }

    /// Raw key bytes, for wrapping this key under another key.
    pub(crate) fn as_bytes(&self) -> &[u8; KEY_LEN] {
        &self.0
    }

    pub(crate) fn cipher(&self) -> Result<XChaCha20Poly1305> {
        XChaCha20Poly1305::new_from_slice(&self.0).map_err(|_| CoreError::Encrypt)
    }
}

impl core::fmt::Debug for SecretKey {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("SecretKey([REDACTED])")
    }
}

fn full_aad(aad: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(1 + aad.len());
    out.push(FORMAT_VERSION);
    out.extend_from_slice(aad);
    out
}

/// Encrypts `plaintext` under `key`, binding `aad` (associated data, e.g. an
/// item id). Returns the sealed bytes in format version 1.
pub fn seal(key: &SecretKey, plaintext: &[u8], aad: &[u8]) -> Result<Vec<u8>> {
    let cipher = key.cipher()?;
    let mut nonce = [0u8; NONCE_LEN];
    OsRng.fill_bytes(&mut nonce);
    let aad = full_aad(aad);

    let ciphertext = cipher
        .encrypt(
            XNonce::from_slice(&nonce),
            Payload {
                msg: plaintext,
                aad: &aad,
            },
        )
        .map_err(|_| CoreError::Encrypt)?;

    let mut out = Vec::with_capacity(HEADER_LEN + ciphertext.len());
    out.push(FORMAT_VERSION);
    out.extend_from_slice(&nonce);
    out.extend_from_slice(&ciphertext);
    Ok(out)
}

/// Decrypts bytes produced by [`seal`]. `aad` must match what was sealed.
/// The returned plaintext is zeroized when dropped.
pub fn open(key: &SecretKey, sealed: &[u8], aad: &[u8]) -> Result<Zeroizing<Vec<u8>>> {
    if sealed.len() < HEADER_LEN + TAG_LEN || sealed[0] != FORMAT_VERSION {
        return Err(CoreError::Malformed);
    }
    let (nonce, ciphertext) = sealed[1..].split_at(NONCE_LEN);
    let cipher = key.cipher().map_err(|_| CoreError::Decrypt)?;
    let aad = full_aad(aad);

    cipher
        .decrypt(
            XNonce::from_slice(nonce),
            Payload {
                msg: ciphertext,
                aad: &aad,
            },
        )
        .map(Zeroizing::new)
        .map_err(|_| CoreError::Decrypt)
}

#[cfg(test)]
mod tests {
    use super::*;

    const AAD: &[u8] = b"item-0001";

    #[test]
    fn round_trip() {
        let key = SecretKey::generate();
        let sealed = seal(&key, b"hello vault", AAD).expect("seal");
        let opened = open(&key, &sealed, AAD).expect("open");
        assert_eq!(opened.as_slice(), b"hello vault");
    }

    #[test]
    fn round_trip_empty_plaintext() {
        let key = SecretKey::generate();
        let sealed = seal(&key, b"", AAD).expect("seal");
        assert_eq!(sealed.len(), HEADER_LEN + TAG_LEN);
        let opened = open(&key, &sealed, AAD).expect("open");
        assert!(opened.is_empty());
    }

    #[test]
    fn sealed_layout() {
        let key = SecretKey::generate();
        let sealed = seal(&key, b"abc", AAD).expect("seal");
        assert_eq!(sealed[0], FORMAT_VERSION);
        assert_eq!(sealed.len(), HEADER_LEN + 3 + TAG_LEN);
    }

    #[test]
    fn nonces_are_unique() {
        let key = SecretKey::generate();
        let a = seal(&key, b"same", AAD).expect("seal");
        let b = seal(&key, b"same", AAD).expect("seal");
        assert_ne!(a[1..HEADER_LEN], b[1..HEADER_LEN]);
        assert_ne!(a, b);
    }

    #[test]
    fn wrong_key_fails() {
        let sealed = seal(&SecretKey::generate(), b"secret", AAD).expect("seal");
        let err = open(&SecretKey::generate(), &sealed, AAD).unwrap_err();
        assert_eq!(err, CoreError::Decrypt);
    }

    #[test]
    fn wrong_aad_fails() {
        let key = SecretKey::generate();
        let sealed = seal(&key, b"secret", AAD).expect("seal");
        let err = open(&key, &sealed, b"item-0002").unwrap_err();
        assert_eq!(err, CoreError::Decrypt);
    }

    #[test]
    fn tampered_ciphertext_fails() {
        let key = SecretKey::generate();
        let mut sealed = seal(&key, b"secret", AAD).expect("seal");
        let last = sealed.len() - 1;
        sealed[last] ^= 0x01;
        assert_eq!(open(&key, &sealed, AAD).unwrap_err(), CoreError::Decrypt);
    }

    #[test]
    fn tampered_nonce_fails() {
        let key = SecretKey::generate();
        let mut sealed = seal(&key, b"secret", AAD).expect("seal");
        sealed[1] ^= 0x01;
        assert_eq!(open(&key, &sealed, AAD).unwrap_err(), CoreError::Decrypt);
    }

    #[test]
    fn unknown_version_is_malformed() {
        let key = SecretKey::generate();
        let mut sealed = seal(&key, b"secret", AAD).expect("seal");
        sealed[0] = 2;
        assert_eq!(open(&key, &sealed, AAD).unwrap_err(), CoreError::Malformed);
    }

    #[test]
    fn truncated_is_malformed() {
        let key = SecretKey::generate();
        let sealed = seal(&key, b"secret", AAD).expect("seal");
        let short = &sealed[..HEADER_LEN + TAG_LEN - 1];
        assert_eq!(open(&key, short, AAD).unwrap_err(), CoreError::Malformed);
        assert_eq!(open(&key, &[], AAD).unwrap_err(), CoreError::Malformed);
    }

    #[test]
    fn same_key_bytes_interoperate() {
        let bytes = [7u8; KEY_LEN];
        let sealed = seal(&SecretKey::from_bytes(bytes), b"x", AAD).expect("seal");
        let opened = open(&SecretKey::from_bytes(bytes), &sealed, AAD).expect("open");
        assert_eq!(opened.as_slice(), b"x");
    }

    #[test]
    fn debug_redacts_key() {
        let key = SecretKey::from_bytes([0xAB; KEY_LEN]);
        let shown = format!("{key:?}");
        assert_eq!(shown, "SecretKey([REDACTED])");
        assert!(!shown.contains("171"));
    }
}
