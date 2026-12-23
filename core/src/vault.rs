//! The vault header: key slots that each hold a wrapped copy of the
//! [`MasterKey`].
//!
//! Format v1 (all integers big-endian; see `docs/architecture.md`):
//!
//! ```text
//! offset len  field
//! 0      4    magic "VNVK"
//! 4      1    version = 1
//! 5      4    argon2 memory_kib
//! 9      4    argon2 iterations
//! 13     4    argon2 parallelism
//! 17     16   salt (random per vault, new on every passphrase change)
//! 33     41   key check: seal(MK, "", AAD = "vaultnest/v1/key-check")
//! 74     73   passphrase slot: seal(Argon2id(passphrase), MK)
//! 147    73   recovery slot:   seal(recovery entropy, MK)
//! 220    1    platform slot present (0 or 1)
//! 221    73   platform slot:   seal(platform key, MK)   [only if present]
//! ```
//!
//! Every slot's AAD starts with a distinct label so slots cannot be swapped.
//! The passphrase slot's AAD also covers bytes 0..33 (magic, version, KDF
//! parameters and salt), so editing them makes unlock fail.

use crate::aead::{self, SEALED_OVERHEAD};
use crate::error::{CoreError, Result};
use crate::kdf::{derive_kek, KdfParams, SALT_LEN};
use crate::keys::{unwrap_key, wrap_key, MasterKey, PlatformKey, WRAPPED_KEY_LEN};
use crate::recovery::RecoveryPhrase;

const MAGIC: &[u8; 4] = b"VNVK";
/// Current vault header version.
pub const VAULT_FORMAT_VERSION: u8 = 1;

const KDF_PREFIX_LEN: usize = 4 + 1 + 12 + SALT_LEN;
const KEY_CHECK_LEN: usize = SEALED_OVERHEAD;
/// Length of a header without a platform slot.
pub(crate) const FIXED_LEN: usize = KDF_PREFIX_LEN + KEY_CHECK_LEN + 2 * WRAPPED_KEY_LEN + 1;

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
    /// [`VaultHeader::set_platform_key`] is called.
    pub fn create(passphrase: &[u8], params: KdfParams) -> Result<NewVault> {
        let master_key = MasterKey::generate();
        let recovery_phrase = RecoveryPhrase::generate()?;
        let salt = aead::random_array::<SALT_LEN>();

        let mut header = Self {
            params,
            salt,
            key_check: aead::seal(master_key.secret(), &[], LABEL_KEY_CHECK)?,
            passphrase_slot: Vec::new(),
            recovery_slot: Vec::new(),
            platform_slot: None,
        };
        header.passphrase_slot = header.wrap_passphrase_slot(&master_key, passphrase)?;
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

    /// Unlocks with the passphrase. A wrong passphrase gives
    /// [`CoreError::Decrypt`].
    pub fn unlock_with_passphrase(&self, passphrase: &[u8]) -> Result<MasterKey> {
        let kek = derive_kek(passphrase, &self.salt, &self.params)?;
        let aad = slot_aad(LABEL_PASSPHRASE, &self.kdf_prefix());
        self.checked(unwrap_key(&kek, &self.passphrase_slot, &aad)?)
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
    pub fn change_passphrase(
        &mut self,
        master_key: &MasterKey,
        new_passphrase: &[u8],
        params: KdfParams,
    ) -> Result<()> {
        self.verify(master_key)?;
        let mut updated = self.clone();
        updated.params = params;
        updated.salt = aead::random_array::<SALT_LEN>();
        updated.passphrase_slot = updated.wrap_passphrase_slot(master_key, new_passphrase)?;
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

    /// The header to put in a backup. The platform slot is left out: its key
    /// can't leave the phone. Unless `with_passphrase`, the passphrase slot
    /// is replaced by random bytes, which no passphrase opens and which look
    /// the same, so a short PIN can't be guessed from the backup.
    pub(crate) fn for_backup(&self, with_passphrase: bool) -> Self {
        let mut header = self.clone();
        header.platform_slot = None;
        if !with_passphrase {
            header.salt = aead::random_array();
            let mut slot = aead::random_array::<WRAPPED_KEY_LEN>();
            slot[0] = aead::FORMAT_VERSION;
            header.passphrase_slot = slot.to_vec();
        }
        header
    }

    /// Serializes the header (format v1).
    pub fn to_bytes(&self) -> Vec<u8> {
        let mut out = Vec::with_capacity(FIXED_LEN + WRAPPED_KEY_LEN);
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
        if bytes[4] != VAULT_FORMAT_VERSION {
            return Err(CoreError::UnsupportedVersion(bytes[4]));
        }
        if bytes.len() < FIXED_LEN {
            return Err(CoreError::Malformed);
        }
        let params = KdfParams {
            memory_kib: read_u32(bytes, 5),
            iterations: read_u32(bytes, 9),
            parallelism: read_u32(bytes, 13),
        };
        params.validate()?;
        let mut salt = [0u8; SALT_LEN];
        salt.copy_from_slice(&bytes[17..KDF_PREFIX_LEN]);

        let mut pos = KDF_PREFIX_LEN;
        let mut take = |len: usize| {
            let part = bytes[pos..pos + len].to_vec();
            pos += len;
            part
        };
        let key_check = take(KEY_CHECK_LEN);
        let passphrase_slot = take(WRAPPED_KEY_LEN);
        let recovery_slot = take(WRAPPED_KEY_LEN);
        let flag = take(1)[0];

        let platform_slot = match (flag, bytes.len()) {
            (0, len) if len == FIXED_LEN => None,
            (1, len) if len == FIXED_LEN + WRAPPED_KEY_LEN => Some(bytes[FIXED_LEN..].to_vec()),
            _ => return Err(CoreError::Malformed),
        };

        Ok(Self {
            params,
            salt,
            key_check,
            passphrase_slot,
            recovery_slot,
            platform_slot,
        })
    }

    fn kdf_prefix(&self) -> [u8; KDF_PREFIX_LEN] {
        let mut out = [0u8; KDF_PREFIX_LEN];
        out[..4].copy_from_slice(MAGIC);
        out[4] = VAULT_FORMAT_VERSION;
        out[5..9].copy_from_slice(&self.params.memory_kib.to_be_bytes());
        out[9..13].copy_from_slice(&self.params.iterations.to_be_bytes());
        out[13..17].copy_from_slice(&self.params.parallelism.to_be_bytes());
        out[17..].copy_from_slice(&self.salt);
        out
    }

    fn wrap_passphrase_slot(&self, master_key: &MasterKey, passphrase: &[u8]) -> Result<Vec<u8>> {
        let kek = derive_kek(passphrase, &self.salt, &self.params)?;
        let aad = slot_aad(LABEL_PASSPHRASE, &self.kdf_prefix());
        wrap_key(&kek, master_key.secret(), &aad)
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

    const PASS: &[u8] = b"correct horse battery staple";

    fn new_vault() -> NewVault {
        VaultHeader::create(PASS, KdfParams::TEST).expect("create")
    }

    fn same_key(a: &MasterKey, b: &MasterKey) -> bool {
        a.secret().as_bytes() == b.secret().as_bytes()
    }

    #[test]
    fn passphrase_round_trip() {
        let v = new_vault();
        let mk = v.header.unlock_with_passphrase(PASS).expect("unlock");
        assert!(same_key(&mk, &v.master_key));
    }

    #[test]
    fn passphrase_round_trip_with_real_mobile_params() {
        let v = VaultHeader::create(PASS, KdfParams::MOBILE).expect("create");
        let parsed = VaultHeader::from_bytes(&v.header.to_bytes()).expect("parse");
        assert_eq!(parsed.kdf_params(), KdfParams::MOBILE);
        let mk = parsed.unlock_with_passphrase(PASS).expect("unlock");
        assert!(same_key(&mk, &v.master_key));
    }

    #[test]
    fn wrong_passphrase_fails() {
        let v = new_vault();
        let err = v
            .header
            .unlock_with_passphrase(b"correct horse battery stapler")
            .unwrap_err();
        assert_eq!(err, CoreError::Decrypt);
        assert_eq!(
            v.header.unlock_with_passphrase(b"").unwrap_err(),
            CoreError::EmptyPassphrase
        );
    }

    #[test]
    fn create_rejects_empty_passphrase_and_bad_params() {
        assert_eq!(
            VaultHeader::create(b"", KdfParams::TEST).unwrap_err(),
            CoreError::EmptyPassphrase
        );
        let bad = KdfParams {
            iterations: 0,
            ..KdfParams::TEST
        };
        assert_eq!(VaultHeader::create(PASS, bad).unwrap_err(), CoreError::Kdf);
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
                .change_passphrase(&b.master_key, b"new", KdfParams::TEST)
                .unwrap_err(),
            CoreError::Decrypt
        );
        // Unchanged after the failed attempts.
        assert!(a.header.unlock_with_passphrase(PASS).is_ok());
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
            .change_passphrase(&v.master_key, b"new passphrase", KdfParams::TEST)
            .expect("change");
        assert_ne!(v.header.salt, old_salt);
        assert_eq!(
            v.header.unlock_with_passphrase(PASS).unwrap_err(),
            CoreError::Decrypt
        );
        assert!(same_key(
            &v.header
                .unlock_with_passphrase(b"new passphrase")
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
            parsed.unlock_with_passphrase(PASS).expect("passphrase"),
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
        assert!(parsed.unlock_with_passphrase(PASS).is_ok());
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
            let result = VaultHeader::from_bytes(&t).and_then(|h| h.unlock_with_passphrase(PASS));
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
        assert!(h.unlock_with_passphrase(PASS).is_err());
        assert!(h.unlock_with_recovery_phrase(&v.recovery_phrase).is_err());
    }
}
