//! Passphrase key derivation with Argon2id (RFC 9106).
//!
//! Default parameters, [`KdfParams::MOBILE`]: 64 MiB memory, 3 passes,
//! 1 lane. That is RFC 9106's second recommended option, with one lane
//! because the implementation is single-threaded. It is well above OWASP's
//! minimum (19 MiB, 2 passes) and takes roughly 0.3–1 s on a mid-range
//! phone. Parameters are stored in the vault header, so they can be raised
//! later by re-wrapping (see `VaultHeader::change_passphrase`).

use argon2::{Algorithm, Argon2, Block, Params, Version};
use zeroize::{Zeroize, Zeroizing};

use crate::aead::{SecretKey, KEY_LEN};
use crate::error::{CoreError, Result};

/// Length of the random per-vault salt.
pub const SALT_LEN: usize = 16;

/// Argon2id cost parameters.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct KdfParams {
    /// Memory cost in KiB.
    pub memory_kib: u32,
    /// Number of passes (time cost).
    pub iterations: u32,
    /// Degree of parallelism (lanes).
    pub parallelism: u32,
}

/// Lowest accepted memory cost. Relaxed only in this crate's own tests so
/// they run quickly; release and debug builds of the app use the real floor.
const MIN_MEMORY_KIB: u32 = if cfg!(test) { 8 } else { 19 * 1024 };
/// Lowest accepted number of passes.
const MIN_ITERATIONS: u32 = if cfg!(test) { 1 } else { 2 };
/// Upper bounds stop a tampered header from forcing huge memory use.
const MAX_MEMORY_KIB: u32 = 1024 * 1024;
const MAX_ITERATIONS: u32 = 32;
const MAX_PARALLELISM: u32 = 8;

impl KdfParams {
    /// Default for new vaults on phones: 64 MiB, 3 passes, 1 lane.
    pub const MOBILE: Self = Self {
        memory_kib: 64 * 1024,
        iterations: 3,
        parallelism: 1,
    };

    /// Cheap parameters for unit tests only.
    #[cfg(test)]
    pub(crate) const TEST: Self = Self {
        memory_kib: 8,
        iterations: 1,
        parallelism: 1,
    };

    /// Checks the parameters are within the accepted range.
    pub fn validate(&self) -> Result<()> {
        let ok = (MIN_MEMORY_KIB..=MAX_MEMORY_KIB).contains(&self.memory_kib)
            && (MIN_ITERATIONS..=MAX_ITERATIONS).contains(&self.iterations)
            && (1..=MAX_PARALLELISM).contains(&self.parallelism)
            && self.memory_kib >= 8 * self.parallelism;
        if ok {
            Ok(())
        } else {
            Err(CoreError::Kdf)
        }
    }
}

/// Derives a key-encryption key from a passphrase.
pub(crate) fn derive_kek(
    passphrase: &[u8],
    salt: &[u8; SALT_LEN],
    params: &KdfParams,
) -> Result<SecretKey> {
    if passphrase.is_empty() {
        return Err(CoreError::EmptyPassphrase);
    }
    params.validate()?;
    let argon_params = Params::new(
        params.memory_kib,
        params.iterations,
        params.parallelism,
        Some(KEY_LEN),
    )
    .map_err(|_| CoreError::Kdf)?;
    // Argon2 doesn't wipe its working memory, from which the key follows.
    let mut memory = vec![Block::default(); argon_params.block_count()];
    let argon = Argon2::new(Algorithm::Argon2id, Version::V0x13, argon_params);

    let mut out = Zeroizing::new([0u8; KEY_LEN]);
    let result = argon.hash_password_into_with_memory(passphrase, salt, out.as_mut(), &mut memory);
    memory.iter_mut().for_each(Zeroize::zeroize);
    result.map_err(|_| CoreError::Kdf)?;
    Ok(SecretKey::from_bytes(*out))
}

#[cfg(test)]
mod tests {
    use super::*;

    const SALT: [u8; SALT_LEN] = [3; SALT_LEN];

    #[test]
    fn deterministic_for_same_inputs() {
        let a = derive_kek(b"pass", &SALT, &KdfParams::TEST).expect("kdf");
        let b = derive_kek(b"pass", &SALT, &KdfParams::TEST).expect("kdf");
        assert_eq!(a.as_bytes(), b.as_bytes());
    }

    #[test]
    fn differs_by_passphrase_salt_and_params() {
        let base = derive_kek(b"pass", &SALT, &KdfParams::TEST).expect("kdf");
        let other_pass = derive_kek(b"Pass", &SALT, &KdfParams::TEST).expect("kdf");
        let other_salt = derive_kek(b"pass", &[4; SALT_LEN], &KdfParams::TEST).expect("kdf");
        let mut params = KdfParams::TEST;
        params.iterations = 2;
        let other_params = derive_kek(b"pass", &SALT, &params).expect("kdf");
        assert_ne!(base.as_bytes(), other_pass.as_bytes());
        assert_ne!(base.as_bytes(), other_salt.as_bytes());
        assert_ne!(base.as_bytes(), other_params.as_bytes());
    }

    #[test]
    fn matches_the_library_with_its_own_memory() {
        let p = KdfParams::TEST;
        let params = Params::new(p.memory_kib, p.iterations, p.parallelism, Some(KEY_LEN));
        let mut expected = [0u8; KEY_LEN];
        Argon2::new(Algorithm::Argon2id, Version::V0x13, params.expect("params"))
            .hash_password_into(b"pass", &SALT, &mut expected)
            .expect("hash");
        let key = derive_kek(b"pass", &SALT, &p).expect("kdf");
        assert!(key.as_bytes() == &expected);
    }

    #[test]
    fn rejects_empty_passphrase() {
        assert_eq!(
            derive_kek(b"", &SALT, &KdfParams::TEST).unwrap_err(),
            CoreError::EmptyPassphrase
        );
    }

    #[test]
    fn mobile_params_are_valid() {
        assert!(KdfParams::MOBILE.validate().is_ok());
    }

    #[test]
    fn rejects_out_of_range_params() {
        let bad = [
            KdfParams {
                memory_kib: MAX_MEMORY_KIB + 1,
                ..KdfParams::MOBILE
            },
            KdfParams {
                iterations: 0,
                ..KdfParams::MOBILE
            },
            KdfParams {
                iterations: MAX_ITERATIONS + 1,
                ..KdfParams::MOBILE
            },
            KdfParams {
                parallelism: 0,
                ..KdfParams::MOBILE
            },
            KdfParams {
                parallelism: MAX_PARALLELISM + 1,
                ..KdfParams::MOBILE
            },
            KdfParams {
                memory_kib: 8,
                iterations: 1,
                parallelism: 2,
            },
        ];
        for params in bad {
            assert_eq!(params.validate().unwrap_err(), CoreError::Kdf, "{params:?}");
        }
    }

    #[test]
    fn real_mobile_params_derive() {
        // Exercises the production cost once (argon2 is optimised in dev builds).
        let key = derive_kek(b"correct horse", &SALT, &KdfParams::MOBILE).expect("kdf");
        assert_ne!(key.as_bytes(), &[0u8; KEY_LEN]);
    }
}
