//! A key that can't leave this device, for the passphrase slot (R3).
//!
//! The passphrase slot is wrapped twice: by a key from the passphrase alone
//! (Argon2id), and by a key that the device's secure hardware computes from
//! that one. So whoever copies the files can't try passphrases elsewhere:
//! every guess needs this device.
//!
//! The platform supplies the hardware part as a [`DeviceKey`]. It is only
//! ever an addition: if it turned out to be worthless, what Argon2id gives
//! would still protect the slot.

use thiserror::Error;
use zeroize::Zeroizing;

use crate::aead::{random_array, SecretKey, KEY_LEN};
use crate::error::Result;

/// A key in the device's secure hardware, which can be used but not read. With
/// Android's Keystore it is an HMAC-SHA256 key. The Secure Enclave of iOS has
/// none, so there it is key agreement with a key derivation (`HardwareKey.swift`).
pub trait DeviceKey: Send + Sync {
    /// Creates the key if there is none.
    fn ensure(&self) -> core::result::Result<(), DeviceKeyError>;

    /// What the key makes of `input`: always the same, and useless for telling
    /// what it makes of another. Must never create a key.
    fn mac(
        &self,
        input: &[u8; KEY_LEN],
    ) -> core::result::Result<Zeroizing<[u8; KEY_LEN]>, DeviceKeyError>;
}

/// Why a [`DeviceKey`] can't be used.
#[derive(Debug, Error, Clone, Copy, PartialEq, Eq)]
pub enum DeviceKeyError {
    /// The key is gone for good. Only the recovery phrase opens the vault.
    #[error("device key is lost")]
    Lost,
    /// It doesn't work right now, or this device has none.
    #[error("device key is unavailable")]
    Unavailable,
}

/// `key`, created if needed, if it can be relied on: the same input must give
/// the same output, and another input another one.
pub(crate) fn usable(key: Option<&dyn DeviceKey>) -> Option<&dyn DeviceKey> {
    let key = key?;
    key.ensure().ok()?;
    let (a, b) = (random_array(), random_array());
    let first = key.mac(&a).ok()?;
    let other = key.mac(&b).ok()?;
    let again = key.mac(&a).ok()?;
    (*first == *again && *first != *other).then_some(key)
}

/// The second wrapping key, from the first.
pub(crate) fn derive(key: &dyn DeviceKey, kek: &SecretKey) -> Result<SecretKey> {
    Ok(SecretKey::from_bytes(*key.mac(kek.as_bytes())?))
}

#[cfg(test)]
pub(crate) mod tests {
    use std::sync::Mutex;

    use super::*;
    use crate::aead;

    /// Stands in for secure hardware. Not HMAC, but a keyed function of the
    /// input too.
    pub(crate) struct FakeDevice(Mutex<State>);

    #[derive(Default)]
    struct State {
        key: Option<[u8; KEY_LEN]>,
        broken: bool,
        constant: bool,
    }

    impl FakeDevice {
        pub(crate) fn new() -> Self {
            Self(Mutex::default())
        }

        fn state(&self) -> std::sync::MutexGuard<'_, State> {
            self.0.lock().expect("state")
        }

        /// As after a factory reset, or on another phone.
        pub(crate) fn lose_key(&self) {
            self.state().key = None;
        }

        pub(crate) fn set_broken(&self, broken: bool) {
            self.state().broken = broken;
        }

        fn set_constant(&self) {
            self.state().constant = true;
        }
    }

    impl DeviceKey for FakeDevice {
        fn ensure(&self) -> core::result::Result<(), DeviceKeyError> {
            let mut state = self.state();
            if state.broken {
                return Err(DeviceKeyError::Unavailable);
            }
            state.key.get_or_insert_with(random_array);
            Ok(())
        }

        fn mac(
            &self,
            input: &[u8; KEY_LEN],
        ) -> core::result::Result<Zeroizing<[u8; KEY_LEN]>, DeviceKeyError> {
            let state = self.state();
            if state.broken {
                return Err(DeviceKeyError::Unavailable);
            }
            if state.constant {
                return Ok(Zeroizing::new([1; KEY_LEN]));
            }
            let key = SecretKey::from_bytes(state.key.ok_or(DeviceKeyError::Lost)?);
            let kdf = crate::kdf::KdfParams::TEST;
            let salt: [u8; 16] = input[..16].try_into().expect("16 bytes");
            let mut secret = key.as_bytes().to_vec();
            secret.extend_from_slice(input);
            let out = crate::kdf::derive_kek(&secret, &salt, &kdf).expect("kdf");
            Ok(Zeroizing::new(*out.as_bytes()))
        }
    }

    #[test]
    fn only_a_reliable_key_is_used() {
        let device = FakeDevice::new();
        assert!(usable(None).is_none());
        assert!(usable(Some(&device)).is_some());
        device.set_broken(true);
        assert!(usable(Some(&device)).is_none());
        device.set_broken(false);
        device.set_constant();
        assert!(usable(Some(&device)).is_none());
    }

    #[test]
    fn derives_from_both_keys() {
        let (device, other) = (FakeDevice::new(), FakeDevice::new());
        device.ensure().expect("ensure");
        other.ensure().expect("ensure");
        let (a, b) = (aead::SecretKey::generate(), aead::SecretKey::generate());
        let key = |d: &FakeDevice, k| *derive(d, k).expect("derive").as_bytes();
        assert!(key(&device, &a) == key(&device, &a));
        assert!(key(&device, &a) != key(&device, &b));
        assert!(key(&device, &a) != key(&other, &a));
    }
}
