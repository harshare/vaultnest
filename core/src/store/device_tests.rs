//! The passphrase slot that needs this device's key: new vaults, vaults from
//! before it, and what happens when the key can't be used.

use std::fs;
use std::sync::Arc;

use tempfile::TempDir;

use super::*;
use crate::device_key::tests::FakeDevice;

const PIN: &[u8] = b"482913";
const DECOY: &[u8] = b"730264";
const LOST: CoreError = CoreError::DeviceKey(DeviceKeyError::Lost);
const UNAVAILABLE: CoreError = CoreError::DeviceKey(DeviceKeyError::Unavailable);

struct Fixture {
    dir: TempDir,
    store: VaultStore,
    device: Arc<FakeDevice>,
}

/// A store on a device with secure hardware.
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().expect("tempdir");
    let store = VaultStore::open(dir.path()).expect("open");
    let mut f = Fixture {
        dir,
        store,
        device: Arc::new(FakeDevice::new()),
    };
    f.store.set_device_key(f.device.clone());
    f
}

/// The same, with a vault from before the device key.
fn old_vault() -> (Fixture, CreatedVault) {
    let mut f = fixture();
    f.store.device_key = None;
    let created = f.store.create_vault(PIN, KdfParams::TEST).expect("create");
    f.store.set_device_key(f.device.clone());
    (f, created)
}

impl Fixture {
    fn header(&self, vault: VaultId) -> VaultHeader {
        let path = self.store.vault_dir(vault).join(HEADER_FILE);
        VaultHeader::from_bytes(&fs::read(path).expect("read")).expect("parse")
    }

    /// The files on a device with another key, or none.
    fn elsewhere(&self, device: Option<Arc<FakeDevice>>) -> VaultStore {
        let mut store = VaultStore::open(self.dir.path()).expect("open");
        store.device_key = device.map(|d| d as Arc<dyn DeviceKey>);
        store
    }

    fn reset_delay(&mut self) {
        self.store.attempts.clear();
    }
}

#[test]
fn a_new_vault_opens_only_on_this_device() {
    let mut f = fixture();
    let created = f.store.create_vault(PIN, KdfParams::TEST).expect("create");
    assert!(f.header(created.vault_id).is_device_bound());
    f.store.unlock(PIN).expect("unlock");
    f.store.verify_passphrase(PIN).expect("verify");
    f.store.lock();

    assert_eq!(f.elsewhere(None).unlock(PIN), Err(UNAVAILABLE));
    let other = Arc::new(FakeDevice::new());
    assert_eq!(f.elsewhere(Some(other.clone())).unlock(PIN), Err(LOST));
    other.ensure().expect("ensure");
    assert_eq!(
        f.elsewhere(Some(other)).unlock(PIN),
        Err(CoreError::Decrypt)
    );
}

#[test]
fn an_old_vault_is_changed_over_when_opened() {
    let (mut f, created) = old_vault();
    let platform = PlatformKey::from_bytes([7; 32]);
    f.store.unlock(PIN).expect("unlock once");
    f.store.lock();
    assert!(f.header(created.vault_id).is_device_bound());

    // Everything else still works, also after a restart.
    let mut store = f.elsewhere(Some(f.device.clone()));
    store.unlock(PIN).expect("unlock again");
    store.verify_passphrase(PIN).expect("verify");
    store.enroll_platform_key(&platform).expect("enrol");
    store.unlock_with_platform_key(&platform).expect("platform");
    store
        .unlock_with_recovery_phrase(&created.recovery_phrase)
        .expect("recovery");
    let header = f.header(created.vault_id);
    store.unlock(PIN).expect("unlock");
    assert!(
        f.header(created.vault_id) == header,
        "changed over only once"
    );
}

#[test]
fn an_old_vault_opens_when_it_cannot_be_changed_over() {
    let (mut f, created) = old_vault();
    f.device.set_broken(true);
    f.store.unlock(PIN).expect("unlock");
    f.store.lock();
    assert!(!f.header(created.vault_id).is_device_bound());
    // The other ways in don't know the passphrase, so they change nothing.
    f.device.set_broken(false);
    f.store
        .unlock_with_recovery_phrase(&created.recovery_phrase)
        .expect("recovery");
    assert!(!f.header(created.vault_id).is_device_bound());
    f.store.verify_passphrase(PIN).expect("verify");
    assert!(f.header(created.vault_id).is_device_bound());
}

/// A vault made by the release before the device key (`testdata`), with the
/// PIN 482913.
#[test]
fn a_vault_from_the_last_release_is_changed_over() {
    let mut f = fixture();
    let id = VaultId::from_hex("6752c1c75222ddb7a7a6b02312358402").expect("id");
    let dir = f.store.vault_dir(id);
    fs::create_dir_all(dir.join(RECORDS_DIR)).expect("dir");
    fs::create_dir_all(dir.join(BLOBS_DIR)).expect("dir");
    let settings = dir
        .join(RECORDS_DIR)
        .join("651b6f3a51eb189f6f3c32114837e460");
    fs::write(settings, include_bytes!("testdata/vault_v1_settings")).expect("write");
    let header = include_bytes!("testdata/vault_v1_header");
    fs::write(dir.join(HEADER_FILE), header).expect("write");

    assert_eq!(f.store.unlock(PIN), Ok(id));
    let item = f
        .store
        .import(
            &b"kept"[..],
            ImportRequest::new("a", ItemType::File, 1_700_000_000),
        )
        .expect("import");
    f.store.lock();
    assert!(f.header(id).is_device_bound());
    assert_eq!(f.store.unlock(PIN), Ok(id));
    let mut out = Vec::new();
    f.store.read_stream(item, &mut out).expect("read");
    assert_eq!(out, b"kept");
    assert!(!f.store.recovery_phrase_confirmed().expect("setting"));
}

#[test]
fn patterns_of_both_grids_open_after_the_change() {
    for (pattern, wrong) in [
        (&b"pattern5:gfcmlqr"[..], &b"pattern5:gfcmlq"[..]),
        // From when the grid had 3x3 dots.
        (b"pattern:4103678", b"pattern:410367"),
    ] {
        let mut f = fixture();
        f.store.device_key = None;
        let id = f
            .store
            .create_vault(pattern, KdfParams::TEST)
            .expect("create")
            .vault_id;
        f.store.set_device_key(f.device.clone());
        assert!(!f.header(id).is_device_bound());

        assert_eq!(f.store.unlock(pattern), Ok(id));
        f.store.lock();
        assert!(f.header(id).is_device_bound());
        assert_eq!(f.store.unlock(wrong), Err(CoreError::Decrypt));
        assert_eq!(f.store.unlock(pattern), Ok(id));

        // An old one can still be replaced by a new one.
        f.store.verify_passphrase(pattern).expect("verify");
        f.store
            .change_passphrase(b"pattern5:bfgmlqr", KdfParams::TEST)
            .expect("change");
        assert_eq!(f.store.unlock(b"pattern5:bfgmlqr"), Ok(id));
    }
}

#[test]
fn stopping_while_changing_over_leaves_a_vault_that_opens() {
    let (mut f, created) = old_vault();
    // Stopped before the new header replaced the old one.
    let dir = f.store.vault_dir(created.vault_id);
    let old = fs::read(dir.join(HEADER_FILE)).expect("read");
    f.store.unlock(PIN).expect("unlock");
    f.store.lock();
    fs::write(dir.join(HEADER_FILE), &old).expect("write");
    f.store.unlock(PIN).expect("the old header still opens");
    assert!(f.header(created.vault_id).is_device_bound());
}

#[test]
fn a_lost_key_leaves_the_recovery_phrase() {
    let mut f = fixture();
    let created = f.store.create_vault(PIN, KdfParams::TEST).expect("create");
    f.device.lose_key();
    // Not taken for a wrong passphrase, and no new key hides what happened.
    assert_eq!(f.store.unlock(PIN), Err(LOST));
    assert_eq!(f.store.unlock(PIN), Err(LOST));
    f.store
        .unlock_with_recovery_phrase(&created.recovery_phrase)
        .expect("recovery");
    f.store
        .change_passphrase(b"195027", KdfParams::TEST)
        .expect("change");
    f.store.lock();
    assert!(f.header(created.vault_id).is_device_bound());
    f.store.unlock(b"195027").expect("new passphrase, new key");
}

#[test]
fn guesses_count_while_the_key_does_not_work() {
    let mut f = fixture();
    f.store.create_vault(PIN, KdfParams::TEST).expect("create");
    f.device.set_broken(true);
    let mut last = Ok(());
    for _ in 0..20 {
        last = f.store.unlock(b"000000").map(|_| ());
        if last == Err(CoreError::TooManyAttempts) {
            break;
        }
        assert_eq!(last, Err(UNAVAILABLE));
    }
    assert_eq!(last, Err(CoreError::TooManyAttempts));
    f.device.set_broken(false);
    f.reset_delay();
    f.store.unlock(PIN).expect("works again");
}

#[test]
fn both_vaults_need_the_key_and_keep_different_passphrases() {
    let (mut f, real) = old_vault();
    f.store.unlock(PIN).expect("unlock");
    f.store.verify_passphrase(PIN).expect("verify");
    let decoy = f.store.create_vault(DECOY, KdfParams::TEST).expect("decoy");
    assert_eq!(f.store.unlock(PIN), Ok(real.vault_id));
    assert_eq!(f.store.unlock(DECOY), Ok(decoy.vault_id));
    assert!(
        f.header(real.vault_id).is_device_bound() && f.header(decoy.vault_id).is_device_bound()
    );

    f.store.verify_passphrase(DECOY).expect("verify");
    let change = |f: &mut Fixture, new| f.store.change_passphrase(new, KdfParams::TEST);
    assert_eq!(change(&mut f, PIN), Err(CoreError::PassphraseInUse));
    // It can't be told whether another vault has it.
    f.device.set_broken(true);
    assert_eq!(change(&mut f, b"195027"), Err(UNAVAILABLE));
    f.device.set_broken(false);
    assert_eq!(change(&mut f, b"195027"), Ok(()));
}

#[test]
fn a_new_recovery_phrase_works_without_the_device_key() {
    // Also for a vault that is changed over at the same time.
    for old in [false, true] {
        let (mut f, words) = if old {
            let (f, created) = old_vault();
            (f, created.recovery_phrase)
        } else {
            let mut f = fixture();
            let created = f.store.create_vault(PIN, KdfParams::TEST).expect("create");
            (f, created.recovery_phrase)
        };
        let vault = f.store.unlock_with_recovery_phrase(&words).expect("words");
        f.store.confirm_recovery_phrase().expect("confirm");
        f.store.verify_passphrase(PIN).expect("verify");
        assert!(f.header(vault).is_device_bound());

        // Stopping halfway keeps the old phrase.
        let lost = f.store.renew_recovery_phrase().expect("renew");
        assert_eq!(f.store.unlock(PIN), Ok(vault));
        let mut other = f.elsewhere(None);
        assert_eq!(
            other.unlock_with_recovery_phrase(&lost),
            Err(CoreError::Decrypt)
        );
        assert_eq!(other.unlock_with_recovery_phrase(&words), Ok(vault));

        f.store.verify_passphrase(PIN).expect("verify");
        let new = f.store.renew_recovery_phrase().expect("renew");
        f.store.confirm_recovery_phrase().expect("confirm");
        assert!(f.header(vault).is_device_bound());
        assert_eq!(f.store.unlock(PIN), Ok(vault), "the PIN stays");
        let mut other = f.elsewhere(None);
        assert_eq!(
            other.unlock_with_recovery_phrase(&words),
            Err(CoreError::Decrypt)
        );
        assert_eq!(other.unlock_with_recovery_phrase(&new), Ok(vault));

        // The way back in when the phone has lost its key.
        let device = Arc::new(FakeDevice::new());
        let mut reset = f.elsewhere(Some(device));
        assert_eq!(reset.unlock(PIN), Err(LOST));
        reset.unlock_with_recovery_phrase(&new).expect("new words");
        reset
            .change_passphrase(b"another", KdfParams::TEST)
            .expect("new PIN");
        assert_eq!(reset.unlock(b"another"), Ok(vault));
    }
}
