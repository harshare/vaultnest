//! The vault header: key slots that each hold a wrapped copy of the
//! [`MasterKey`].
//!
//! Format v2 (all integers big-endian; see `docs/architecture.md`):
//!
//! ```text
//! offset len  field
//! 0      4    magic "VNVK"
//! 4      1    version = 2
//! 5      4    argon2 memory_kib
//! 9      4    argon2 iterations
//! 13     4    argon2 parallelism
//! 17     16   salt (random per vault, new on every passphrase change)
//! 33     41   key check: seal(MK, "", AAD = "vaultnest/v1/key-check")
//! 74     114  passphrase slot: seal(D, seal(K, MK)), where
//!             K = Argon2id(passphrase) and D = the device key's HMAC of K
//! 188    73   recovery slot:   seal(recovery entropy, MK)
//! 261    1    platform slot present (0 or 1)
//! 262    73   platform slot:   seal(platform key, MK)   [only if present]
//! ```
//!
//! Format v1 is the same with version = 1 and a passphrase slot of 73 bytes,
//! seal(K, MK), without the device key. It is used in backups, which have to
//! open on another device, on devices that have no such key, and in vaults
//! from before v2 until they are next opened with the passphrase.
//!
//! Every slot's AAD starts with a distinct label so slots cannot be swapped.
//! The passphrase slot's AAD also covers bytes 0..33 (magic, version, KDF
//! parameters and salt), so editing them makes unlock fail.

use crate::aead::{self, SEALED_OVERHEAD};
use crate::device_key::{self, DeviceKey, DeviceKeyError};
use crate::error::{CoreError, Result};
use crate::kdf::{derive_kek, KdfParams, SALT_LEN};
use crate::keys::{unwrap_key, wrap_key, MasterKey, PlatformKey, WRAPPED_KEY_LEN};
use crate::recovery::RecoveryPhrase;

const MAGIC: &[u8; 4] = b"VNVK";
/// Version of a header whose passphrase slot needs only the passphrase.
pub const VAULT_FORMAT_V1: u8 = 1;
/// Version of a header whose passphrase slot also needs the device key.
pub const VAULT_FORMAT_V2: u8 = 2;

const KDF_PREFIX_LEN: usize = 4 + 1 + 12 + SALT_LEN;
const KEY_CHECK_LEN: usize = SEALED_OVERHEAD;
/// Length of a v1 header without a platform slot.
pub(crate) const FIXED_LEN: usize = KDF_PREFIX_LEN + KEY_CHECK_LEN + 2 * WRAPPED_KEY_LEN + 1;

/// Length of a passphrase slot that needs the device key.
const BOUND_SLOT_LEN: usize = WRAPPED_KEY_LEN + SEALED_OVERHEAD;
/// Length of a [`VaultHeader::portable_slot`].
const PORTABLE_LEN: usize = KDF_PREFIX_LEN + WRAPPED_KEY_LEN;

const LABEL_KEY_CHECK: &[u8] = b"vaultnest/v1/key-check";
const LABEL_PASSPHRASE: &[u8] = b"vaultnest/v1/slot/passphrase";
const LABEL_RECOVERY: &[u8] = b"vaultnest/v1/slot/recovery";
const LABEL_PLATFORM: &[u8] = b"vaultnest/v1/slot/platform";

/// Key slots for one vault. Contains only wrapped keys, so it is safe to
/// store and back up; it is not secret.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultHeader {
    params: KdfParams,
    salt: [u8; SALT_LEN],
    /// Whether the passphrase slot needs the device key: format v2.
    device_bound: bool,
    key_check: Vec<u8>,
    passphrase_slot: Vec<u8>,
    recovery_slot: Vec<u8>,
    platform_slot: Option<Vec<u8>>,
}

/// Result of [`VaultHeader::create`].
#[derive(Debug)]
pub struct NewVault {
    /// The new master key, ready to use.
    pub master_key: MasterKey,
    /// The header to store.
    pub header: VaultHeader,
    /// Show to the user once, then drop. It is not stored anywhere.
    pub recovery_phrase: RecoveryPhrase,
}

impl VaultHeader {
    /// Creates a vault: a new master key, a passphrase slot, a recovery
    /// phrase and its slot. No platform slot until
    /// [`VaultHeader::set_platform_key`] is called. With a `device` key, the
    /// passphrase works only together with it.
    pub fn create(
        passphrase: &[u8],
        params: KdfParams,
        device: Option<&dyn DeviceKey>,
    ) -> Result<NewVault> {
        let master_key = MasterKey::generate();
        let recovery_phrase = RecoveryPhrase::generate()?;
        let salt = aead::random_array::<SALT_LEN>();

        let mut header = Self {
            params,
            salt,
            device_bound: device.is_some(),
            key_check: aead::seal(master_key.secret(), &[], LABEL_KEY_CHECK)?,
            passphrase_slot: Vec::new(),
            recovery_slot: Vec::new(),
            platform_slot: None,
        };
        header.passphrase_slot = header.wrap_passphrase_slot(&master_key, passphrase, device)?;
        header.recovery_slot = wrap_recovery_slot(&master_key, &recovery_phrase)?;

        Ok(NewVault {
            master_key,
            header,
            recovery_phrase,
        })
    }

    /// The KDF parameters of the passphrase slot.
    pub fn kdf_params(&self) -> KdfParams {
        self.params
    }

    /// Whether a platform (biometric) key is enrolled.
    pub fn has_platform_key(&self) -> bool {
        self.platform_slot.is_some()
    }

    /// Whether the passphrase works only together with the device key.
    pub fn is_device_bound(&self) -> bool {
        self.device_bound
    }

    /// Unlocks with the passphrase, and the `device` key if this header needs
    /// it. A wrong passphrase gives [`CoreError::Decrypt`]; without the
    /// device key it fails with [`CoreError::DeviceKey`].
    pub fn unlock_with_passphrase(
        &self,
        passphrase: &[u8],
        device: Option<&dyn DeviceKey>,
    ) -> Result<MasterKey> {
        let kek = derive_kek(passphrase, &self.salt, &self.params)?;
        let aad = slot_aad(LABEL_PASSPHRASE, &self.kdf_prefix());
        let key = if self.device_bound {
            let device = device.ok_or(DeviceKeyError::Unavailable)?;
            let outer = device_key::derive(device, &kek)?;
            unwrap_key(
                &kek,
                &aead::open(&outer, &self.passphrase_slot, &aad)?,
                &aad,
            )?
        } else {
            unwrap_key(&kek, &self.passphrase_slot, &aad)?
        };
        self.checked(key)
    }

    /// Unlocks with the recovery phrase.
    pub fn unlock_with_recovery_phrase(&self, phrase: &RecoveryPhrase) -> Result<MasterKey> {
        let aad = slot_aad(LABEL_RECOVERY, &[]);
        self.checked(unwrap_key(&phrase.kek()?, &self.recovery_slot, &aad)?)
    }

    /// Unlocks with the platform key supplied by the app.
    pub fn unlock_with_platform_key(&self, key: &PlatformKey) -> Result<MasterKey> {
        let slot = self
            .platform_slot
            .as_ref()
            .ok_or(CoreError::NoPlatformSlot)?;
        let aad = slot_aad(LABEL_PLATFORM, &[]);
        self.checked(unwrap_key(key.secret(), slot, &aad)?)
    }

    /// Enrols (or replaces) the platform key. `master_key` must belong to
    /// this vault.
    pub fn set_platform_key(&mut self, master_key: &MasterKey, key: &PlatformKey) -> Result<()> {
        self.verify(master_key)?;
        let aad = slot_aad(LABEL_PLATFORM, &[]);
        self.platform_slot = Some(wrap_key(key.secret(), master_key.secret(), &aad)?);
        Ok(())
    }

    /// Removes the platform slot, e.g. when biometrics are turned off or a
    /// new biometric is enrolled on the device.
    pub fn remove_platform_key(&mut self) {
        self.platform_slot = None;
    }

    /// Replaces the passphrase, with a new salt and the given parameters.
    /// Other slots are untouched. `master_key` must belong to this vault.
    /// The new one needs the `device` key if there is one.
    pub fn change_passphrase(
        &mut self,
        master_key: &MasterKey,
        new_passphrase: &[u8],
        params: KdfParams,
        device: Option<&dyn DeviceKey>,
    ) -> Result<()> {
        self.verify(master_key)?;
        let mut updated = self.clone();
        updated.params = params;
        updated.salt = aead::random_array::<SALT_LEN>();
        updated.device_bound = device.is_some();
        updated.passphrase_slot =
            updated.wrap_passphrase_slot(master_key, new_passphrase, device)?;
        *self = updated;
        Ok(())
    }

    /// Replaces the recovery phrase with a new random one, which is
    /// returned to show once. The old phrase stops working. Other slots are
    /// untouched. `master_key` must belong to this vault.
    pub fn renew_recovery_phrase(&mut self, master_key: &MasterKey) -> Result<RecoveryPhrase> {
        self.verify(master_key)?;
        let phrase = RecoveryPhrase::generate()?;
        self.recovery_slot = wrap_recovery_slot(master_key, &phrase)?;
        Ok(phrase)
    }

    /// A copy of the passphrase slot that works without the device key, for
    /// [`VaultHeader::for_backup`]: the first bytes of a v1 header and its
    /// slot. A guess at the passphrase can be tried on it anywhere, so it
    /// must only be stored sealed.
    pub(crate) fn portable_slot(
        &self,
        master_key: &MasterKey,
        passphrase: &[u8],
    ) -> Result<Vec<u8>> {
        if let Some(own) = self.own_portable_slot() {
            return Ok(own);
        }
        let mut copy = self.clone();
        copy.change_passphrase(master_key, passphrase, self.params, None)?;
        copy.own_portable_slot().ok_or(CoreError::Encrypt)
    }

    /// The same, if this header's own slot is like that.
    pub(crate) fn own_portable_slot(&self) -> Option<Vec<u8>> {
        (!self.device_bound).then(|| {
            let mut out = self.kdf_prefix().to_vec();
            out.extend_from_slice(&self.passphrase_slot);
            out
        })
    }

    /// The header to put in a backup, in format v1. The platform slot is left
    /// out: its key can't leave the phone. The passphrase slot is the given
    /// [`VaultHeader::portable_slot`]. Without one it is random bytes, which
    /// no passphrase opens and which look the same, so a short PIN can't be
    /// guessed from the backup.
    pub(crate) fn for_backup(&self, portable: Option<&[u8]>) -> Result<Self> {
        let mut header = self.clone();
        header.platform_slot = None;
        header.device_bound = false;
        if let Some(portable) = portable {
            if portable.len() != PORTABLE_LEN {
                return Err(CoreError::Malformed);
            }
            let (prefix, slot) = portable.split_at(KDF_PREFIX_LEN);
            (header.params, header.salt) = parse_kdf_prefix(prefix)?;
            header.passphrase_slot = slot.to_vec();
        } else {
            header.salt = aead::random_array();
            let mut slot = aead::random_array::<WRAPPED_KEY_LEN>();
            slot[0] = aead::FORMAT_VERSION;
            header.passphrase_slot = slot.to_vec();
        }
        Ok(header)
    }

    /// Serializes the header.
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(FIXED_LEN + SEALED_OVERHEAD + WRAPPED_KEY_LEN);
        out.extend_from_slice(&self.kdf_prefix());
        out.extend_from_slice(&self.key_check);
        out.extend_from_slice(&self.passphrase_slot);
        out.extend_from_slice(&self.recovery_slot);
        match &self.platform_slot {
            Some(slot) => {
                out.push(1);
                out.extend_from_slice(slot);
            }
            None => out.push(0),
        }
        out
    }

    /// Parses a header. Checks structure and KDF parameter bounds only; the
    /// slots are authenticated when unlocking.
    pub fn from_bytes(bytes: &[u8]) -> Result<Self> {
        if bytes.len() < 5 || &bytes[..4] != MAGIC {
            return Err(CoreError::Malformed);
        }
        let (device_bound, slot_len) = match bytes[4] {
            VAULT_FORMAT_V1 => (false, WRAPPED_KEY_LEN),
            VAULT_FORMAT_V2 => (true, BOUND_SLOT_LEN),
            other => return Err(CoreError::UnsupportedVersion(other)),
        };
        let fixed_len = FIXED_LEN - WRAPPED_KEY_LEN + slot_len;
        if bytes.len() < fixed_len {
            return Err(CoreError::Malformed);
        }
        let (params, salt) = parse_kdf_prefix(&bytes[..KDF_PREFIX_LEN])?;

        let mut pos = KDF_PREFIX_LEN;
        let mut take = |len: usize| {
            let part = bytes[pos..pos + len].to_vec();
            pos += len;
            part
        };
        let key_check = take(KEY_CHECK_LEN);
        let passphrase_slot = take(slot_len);
        let recovery_slot = take(WRAPPED_KEY_LEN);
        let flag = take(1)[0];

        let platform_slot = match (flag, bytes.len()) {
            (0, len) if len == fixed_len => None,
            (1, len) if len == fixed_len + WRAPPED_KEY_LEN => Some(bytes[fixed_len..].to_vec()),
            _ => return Err(CoreError::Malformed),
        };

        Ok(Self {
            params,
            salt,
            device_bound,
            key_check,
            passphrase_slot,
            recovery_slot,
            platform_slot,
        })
    }

    fn kdf_prefix(&self) -> [u8; KDF_PREFIX_LEN] {
        let mut out = [0u8; KDF_PREFIX_LEN];
        out[..4].copy_from_slice(MAGIC);
        out[4] = if self.device_bound {
            VAULT_FORMAT_V2
        } else {
            VAULT_FORMAT_V1
        };
        out[5..9].copy_from_slice(&self.params.memory_kib.to_be_bytes());
        out[9..13].copy_from_slice(&self.params.iterations.to_be_bytes());
        out[13..17].copy_from_slice(&self.params.parallelism.to_be_bytes());
        out[17..].copy_from_slice(&self.salt);
        out
    }

    fn wrap_passphrase_slot(
        &self,
        master_key: &MasterKey,
        passphrase: &[u8],
        device: Option<&dyn DeviceKey>,
    ) -> Result<Vec<u8>> {
        let kek = derive_kek(passphrase, &self.salt, &self.params)?;
        let aad = slot_aad(LABEL_PASSPHRASE, &self.kdf_prefix());
        let slot = wrap_key(&kek, master_key.secret(), &aad)?;
        match device {
            Some(device) => aead::seal(&device_key::derive(device, &kek)?, &slot, &aad),
            None => Ok(slot),
        }
    }

    /// Confirms `master_key` belongs to this vault, so a slot is never
    /// re-wrapped with the wrong key.
    fn verify(&self, master_key: &MasterKey) -> Result<()> {
        aead::open(master_key.secret(), &self.key_check, LABEL_KEY_CHECK).map(|_| ())
    }

    fn checked(&self, key: crate::aead::SecretKey) -> Result<MasterKey> {
        let master_key = MasterKey::from_secret(key);
        self.verify(&master_key)?;
        Ok(master_key)
    }
}

fn wrap_recovery_slot(master_key: &MasterKey, phrase: &RecoveryPhrase) -> Result<Vec<u8>> {
    wrap_key(
        &phrase.kek()?,
        master_key.secret(),
        &slot_aad(LABEL_RECOVERY, &[]),
    )
}

/// The KDF parameters and salt from the first bytes of a header.
fn parse_kdf_prefix(prefix: &[u8]) -> Result<(KdfParams, [u8; SALT_LEN])> {
    let params = KdfParams {
        memory_kib: read_u32(prefix, 5),
        iterations: read_u32(prefix, 9),
        parallelism: read_u32(prefix, 13),
    };
    params.validate()?;
    let mut salt = [0u8; SALT_LEN];
    salt.copy_from_slice(&prefix[17..KDF_PREFIX_LEN]);
    Ok((params, salt))
}

fn slot_aad(label: &[u8], extra: &[u8]) -> Vec<u8> {
    let mut aad = Vec::with_capacity(label.len() + extra.len());
    aad.extend_from_slice(label);
    aad.extend_from_slice(extra);
    aad
}

fn read_u32(bytes: &[u8], at: usize) -> u32 {
    let mut b = [0u8; 4];
    b.copy_from_slice(&bytes[at..at + 4]);
    u32::from_be_bytes(b)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::device_key::tests::FakeDevice;

    const PASS: &[u8] = b"correct horse battery staple";

    fn new_vault() -> NewVault {
        VaultHeader::create(PASS, KdfParams::TEST, None).expect("create")
    }

    fn same_key(a: &MasterKey, b: &MasterKey) -> bool {
        a.secret().as_bytes() == b.secret().as_bytes()
    }

    #[test]
    fn passphrase_round_trip() {
        let v = new_vault();
        let mk = v.header.unlock_with_passphrase(PASS, None).expect("unlock");
        assert!(same_key(&mk, &v.master_key));
    }

    #[test]
    fn passphrase_round_trip_with_real_mobile_params() {
        let v = VaultHeader::create(PASS, KdfParams::MOBILE, None).expect("create");
        let parsed = VaultHeader::from_bytes(&v.header.to_bytes()).expect("parse");
        assert_eq!(parsed.kdf_params(), KdfParams::MOBILE);
        let mk = parsed.unlock_with_passphrase(PASS, None).expect("unlock");
        assert!(same_key(&mk, &v.master_key));
    }

    #[test]
    fn wrong_passphrase_fails() {
        let v = new_vault();
        let err = v
            .header
            .unlock_with_passphrase(b"correct horse battery stapler", None)
            .unwrap_err();
        assert_eq!(err, CoreError::Decrypt);
        assert_eq!(
            v.header.unlock_with_passphrase(b"", None).unwrap_err(),
            CoreError::EmptyPassphrase
        );
    }

    #[test]
    fn create_rejects_empty_passphrase_and_bad_params() {
        assert_eq!(
            VaultHeader::create(b"", KdfParams::TEST, None).unwrap_err(),
            CoreError::EmptyPassphrase
        );
        let bad = KdfParams {
            iterations: 0,
            ..KdfParams::TEST
        };
        assert_eq!(
            VaultHeader::create(PASS, bad, None).unwrap_err(),
            CoreError::Kdf
        );
    }

    #[test]
    fn recovery_phrase_unlocks() {
        let v = new_vault();
        let typed = RecoveryPhrase::parse(&v.recovery_phrase.to_words()).expect("parse");
        let mk = v
            .header
            .unlock_with_recovery_phrase(&typed)
            .expect("unlock");
        assert!(same_key(&mk, &v.master_key));
    }

    #[test]
    fn another_vaults_recovery_phrase_fails() {
        let a = new_vault();
        let b = new_vault();
        assert_eq!(
            a.header
                .unlock_with_recovery_phrase(&b.recovery_phrase)
                .unwrap_err(),
            CoreError::Decrypt
        );
    }

    #[test]
    fn platform_key_slot() {
        let mut v = new_vault();
        let pk = PlatformKey::from_bytes([42; 32]);
        assert_eq!(
            v.header.unlock_with_platform_key(&pk).unwrap_err(),
            CoreError::NoPlatformSlot
        );

        v.header
            .set_platform_key(&v.master_key, &pk)
            .expect("enrol");
        assert!(v.header.has_platform_key());
        let mk = v.header.unlock_with_platform_key(&pk).expect("unlock");
        assert!(same_key(&mk, &v.master_key));

        let wrong = PlatformKey::from_bytes([43; 32]);
        assert_eq!(
            v.header.unlock_with_platform_key(&wrong).unwrap_err(),
            CoreError::Decrypt
        );

        v.header.remove_platform_key();
        assert_eq!(
            v.header.unlock_with_platform_key(&pk).unwrap_err(),
            CoreError::NoPlatformSlot
        );
    }

    #[test]
    fn slot_changes_require_this_vaults_master_key() {
        let mut a = new_vault();
        let b = new_vault();
        let pk = PlatformKey::from_bytes([1; 32]);
        assert_eq!(
            a.header.set_platform_key(&b.master_key, &pk).unwrap_err(),
            CoreError::Decrypt
        );
        assert_eq!(
            a.header
                .change_passphrase(&b.master_key, b"new", KdfParams::TEST, None)
                .unwrap_err(),
            CoreError::Decrypt
        );
        // Unchanged after the failed attempts.
        assert!(a.header.unlock_with_passphrase(PASS, None).is_ok());
        assert!(!a.header.has_platform_key());
    }

    #[test]
    fn change_passphrase_keeps_other_slots() {
        let mut v = new_vault();
        let pk = PlatformKey::from_bytes([5; 32]);
        v.header
            .set_platform_key(&v.master_key, &pk)
            .expect("enrol");
        let old_salt = v.header.salt;

        v.header
            .change_passphrase(&v.master_key, b"new passphrase", KdfParams::TEST, None)
            .expect("change");
        assert_ne!(v.header.salt, old_salt);
        assert_eq!(
            v.header.unlock_with_passphrase(PASS, None).unwrap_err(),
            CoreError::Decrypt
        );
        assert!(same_key(
            &v.header
                .unlock_with_passphrase(b"new passphrase", None)
                .expect("new"),
            &v.master_key
        ));
        assert!(v
            .header
            .unlock_with_recovery_phrase(&v.recovery_phrase)
            .is_ok());
        assert!(v.header.unlock_with_platform_key(&pk).is_ok());
    }

    #[test]
    fn renew_recovery_phrase_replaces_only_the_recovery_slot() {
        let mut v = new_vault();
        let other = new_vault();
        let pk = PlatformKey::from_bytes([5; 32]);
        v.header
            .set_platform_key(&v.master_key, &pk)
            .expect("enrol");

        // Another vault's master key is refused and changes nothing.
        let before = v.header.clone();
        assert_eq!(
            v.header
                .renew_recovery_phrase(&other.master_key)
                .unwrap_err(),
            CoreError::Decrypt
        );
        assert_eq!(v.header, before);

        let new = v
            .header
            .renew_recovery_phrase(&v.master_key)
            .expect("renew");
        assert_eq!(
            v.header
                .unlock_with_recovery_phrase(&v.recovery_phrase)
                .unwrap_err(),
            CoreError::Decrypt
        );
        let parsed = VaultHeader::from_bytes(&v.header.to_bytes()).expect("parse");
        for mk in [
            parsed.unlock_with_recovery_phrase(&new).expect("new"),
            parsed
                .unlock_with_passphrase(PASS, None)
                .expect("passphrase"),
            parsed.unlock_with_platform_key(&pk).expect("platform"),
        ] {
            assert!(same_key(&mk, &v.master_key));
        }

        // A flipped bit anywhere in the new slot is detected.
        let slot = KDF_PREFIX_LEN + KEY_CHECK_LEN + WRAPPED_KEY_LEN;
        for at in [slot, slot + 1, slot + WRAPPED_KEY_LEN - 1] {
            let mut bytes = v.header.to_bytes();
            bytes[at] ^= 1;
            let tampered = VaultHeader::from_bytes(&bytes).expect("parse");
            assert!(tampered.unlock_with_recovery_phrase(&new).is_err());
        }
    }

    #[test]
    fn serialization_round_trip_with_and_without_platform_slot() {
        let mut v = new_vault();
        let bytes = v.header.to_bytes();
        assert_eq!(bytes.len(), FIXED_LEN);
        assert_eq!(VaultHeader::from_bytes(&bytes).expect("parse"), v.header);

        v.header
            .set_platform_key(&v.master_key, &PlatformKey::from_bytes([7; 32]))
            .expect("enrol");
        let bytes = v.header.to_bytes();
        assert_eq!(bytes.len(), FIXED_LEN + WRAPPED_KEY_LEN);
        let parsed = VaultHeader::from_bytes(&bytes).expect("parse");
        assert_eq!(parsed, v.header);
        assert!(parsed.unlock_with_passphrase(PASS, None).is_ok());
    }

    #[test]
    fn parse_rejects_bad_magic_version_length_and_flag() {
        let bytes = new_vault().header.to_bytes();

        let mut bad_magic = bytes.clone();
        bad_magic[0] = b'X';
        assert_eq!(
            VaultHeader::from_bytes(&bad_magic).unwrap_err(),
            CoreError::Malformed
        );

        let mut bad_version = bytes.clone();
        bad_version[4] = 9;
        assert_eq!(
            VaultHeader::from_bytes(&bad_version).unwrap_err(),
            CoreError::UnsupportedVersion(9)
        );

        assert_eq!(
            VaultHeader::from_bytes(&bytes[..bytes.len() - 1]).unwrap_err(),
            CoreError::Malformed
        );
        let mut extra = bytes.clone();
        extra.push(0);
        assert_eq!(
            VaultHeader::from_bytes(&extra).unwrap_err(),
            CoreError::Malformed
        );

        let mut bad_flag = bytes.clone();
        bad_flag[FIXED_LEN - 1] = 2;
        assert_eq!(
            VaultHeader::from_bytes(&bad_flag).unwrap_err(),
            CoreError::Malformed
        );
    }

    #[test]
    fn tampering_any_byte_breaks_passphrase_unlock_or_parse() {
        let v = new_vault();
        let bytes = v.header.to_bytes();
        // Every byte up to the end of the passphrase slot is covered.
        for i in 0..KDF_PREFIX_LEN + KEY_CHECK_LEN + WRAPPED_KEY_LEN {
            let mut t = bytes.clone();
            t[i] ^= 0x01;
            let result =
                VaultHeader::from_bytes(&t).and_then(|h| h.unlock_with_passphrase(PASS, None));
            assert!(result.is_err(), "byte {i} not authenticated");
        }
    }

    #[test]
    fn tampering_recovery_slot_breaks_recovery_unlock() {
        let v = new_vault();
        let bytes = v.header.to_bytes();
        let start = KDF_PREFIX_LEN + KEY_CHECK_LEN + WRAPPED_KEY_LEN;
        for i in start..start + WRAPPED_KEY_LEN {
            let mut t = bytes.clone();
            t[i] ^= 0x80;
            let h = VaultHeader::from_bytes(&t);
            let result = h.and_then(|h| h.unlock_with_recovery_phrase(&v.recovery_phrase));
            assert!(result.is_err(), "byte {i} not authenticated");
        }
    }

    #[test]
    fn slots_cannot_be_swapped() {
        let v = new_vault();
        let mut h = v.header.clone();
        std::mem::swap(&mut h.passphrase_slot, &mut h.recovery_slot);
        assert!(h.unlock_with_passphrase(PASS, None).is_err());
        assert!(h.unlock_with_recovery_phrase(&v.recovery_phrase).is_err());
    }

    fn bound_vault() -> (NewVault, FakeDevice) {
        let device = FakeDevice::new();
        device.ensure().expect("ensure");
        let v = VaultHeader::create(PASS, KdfParams::TEST, Some(&device)).expect("create");
        (v, device)
    }

    #[test]
    fn bound_slot_needs_the_passphrase_and_the_device() {
        let (v, device) = bound_vault();
        let bytes = v.header.to_bytes();
        assert_eq!(bytes[4], VAULT_FORMAT_V2);
        assert_eq!(bytes.len(), FIXED_LEN + SEALED_OVERHEAD);
        let h = VaultHeader::from_bytes(&bytes).expect("parse");
        assert_eq!(h, v.header);
        assert!(h.is_device_bound());

        assert!(h.unlock_with_passphrase(PASS, Some(&device)).is_ok());
        let error = |pass, device: Option<&dyn DeviceKey>| {
            h.unlock_with_passphrase(pass, device)
                .map(|_| ())
                .unwrap_err()
        };
        assert_eq!(error(b"wrong", Some(&device)), CoreError::Decrypt);
        let unavailable = CoreError::DeviceKey(DeviceKeyError::Unavailable);
        assert_eq!(error(PASS, None), unavailable);
        device.set_broken(true);
        assert_eq!(error(PASS, Some(&device)), unavailable);
        device.set_broken(false);

        // Another phone, whose key gives other results.
        let other = FakeDevice::new();
        assert_eq!(
            error(PASS, Some(&other)),
            CoreError::DeviceKey(DeviceKeyError::Lost)
        );
        other.ensure().expect("ensure");
        assert_eq!(error(PASS, Some(&other)), CoreError::Decrypt);

        // The recovery phrase doesn't need the device.
        assert!(h.unlock_with_recovery_phrase(&v.recovery_phrase).is_ok());
    }

    #[test]
    fn the_device_alone_does_not_open_the_bound_slot() {
        let (v, device) = bound_vault();
        let kek = derive_kek(PASS, &v.header.salt, &v.header.params).expect("kdf");
        let aad = slot_aad(LABEL_PASSPHRASE, &v.header.kdf_prefix());
        let outer = device_key::derive(&device, &kek).expect("derive");
        // Under the device's layer is another one, not the master key.
        let inner = aead::open(&outer, &v.header.passphrase_slot, &aad).expect("open");
        assert_eq!(inner.len(), WRAPPED_KEY_LEN);
        assert!(unwrap_key(&outer, &inner, &aad).is_err());
        assert!(unwrap_key(&kek, &inner, &aad).is_ok());
        // Bound to the KDF settings and salt.
        assert!(aead::open(&outer, &v.header.passphrase_slot, b"other").is_err());
    }

    #[test]
    fn tampering_a_bound_header_breaks_unlock_or_parse() {
        let (mut v, device) = bound_vault();
        v.header
            .set_platform_key(&v.master_key, &PlatformKey::from_bytes([7; 32]))
            .expect("enrol");
        let bytes = v.header.to_bytes();
        assert_eq!(VaultHeader::from_bytes(&bytes), Ok(v.header.clone()));
        for i in 0..KDF_PREFIX_LEN + KEY_CHECK_LEN + BOUND_SLOT_LEN {
            let mut t = bytes.clone();
            t[i] ^= 1;
            let opened = VaultHeader::from_bytes(&t)
                .and_then(|h| h.unlock_with_passphrase(PASS, Some(&device)));
            assert!(opened.is_err(), "byte {i} not authenticated");
        }
        // Passed off as the other version.
        let mut v1 = bytes.clone();
        v1[4] = VAULT_FORMAT_V1;
        assert_eq!(
            VaultHeader::from_bytes(&v1).unwrap_err(),
            CoreError::Malformed
        );
        for len in 0..bytes.len() {
            // Cutting off just the platform slot leaves the flag set.
            assert!(
                VaultHeader::from_bytes(&bytes[..len]).is_err(),
                "{len} bytes"
            );
        }
    }

    #[test]
    fn change_passphrase_binds_and_releases() {
        let mut v = new_vault();
        let device = FakeDevice::new();
        device.ensure().expect("ensure");
        let params = KdfParams::TEST;
        let mk = &v.master_key;
        v.header
            .change_passphrase(mk, b"new", params, Some(&device))
            .expect("change");
        assert!(v.header.is_device_bound());
        assert!(v
            .header
            .unlock_with_passphrase(b"new", Some(&device))
            .is_ok());
        assert!(v
            .header
            .unlock_with_passphrase(PASS, Some(&device))
            .is_err());
        v.header
            .change_passphrase(mk, b"newer", params, None)
            .expect("change");
        assert!(!v.header.is_device_bound());
        assert!(v.header.unlock_with_passphrase(b"newer", None).is_ok());
    }

    #[test]
    fn backup_header_never_needs_the_device() {
        let (v, _device) = bound_vault();
        let slot = v.header.portable_slot(&v.master_key, PASS).expect("slot");
        let open = v.header.for_backup(Some(&slot)).expect("header");
        let closed = v.header.for_backup(None).expect("header");
        for h in [&open, &closed] {
            assert_eq!(h.to_bytes().len(), FIXED_LEN);
            assert_eq!(h.to_bytes()[4], VAULT_FORMAT_V1);
            assert!(h.unlock_with_recovery_phrase(&v.recovery_phrase).is_ok());
        }
        assert!(open.unlock_with_passphrase(PASS, None).is_ok());
        assert!(open.unlock_with_passphrase(b"wrong", None).is_err());
        assert!(closed.unlock_with_passphrase(PASS, None).is_err());
        assert!(v.header.for_backup(Some(&slot[1..])).is_err());
    }
}
