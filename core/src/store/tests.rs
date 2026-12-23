use std::collections::BTreeSet;
use std::fs;
use std::path::Path;

use tempfile::TempDir;

use super::thumbnail::tests::png;
use super::*;

const REAL: &[u8] = b"real vault passphrase";
const DECOY: &[u8] = b"decoy vault passphrase";

struct Fixture {
    _dir: TempDir,
    root: PathBuf,
    store: VaultStore,
    recovery: RecoveryPhrase,
    vault: VaultId,
}

/// A store with one vault (passphrase `REAL`), unlocked.
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().expect("tempdir");
    let root = dir.path().to_path_buf();
    let mut store = VaultStore::open(&root).expect("open");
    let created = store.create_vault(REAL, KdfParams::TEST).expect("create");
    assert!(!store.is_unlocked(), "create leaves the vault locked");
    let vault = store.unlock(REAL).expect("unlock");
    assert_eq!(vault, created.vault_id);
    Fixture {
        _dir: dir,
        root,
        store,
        recovery: created.recovery_phrase,
        vault,
    }
}

fn import_bytes(store: &mut VaultStore, data: &[u8], request: ImportRequest) -> ItemId {
    store.import(data, request).expect("import")
}

fn read_all(store: &VaultStore, id: ItemId) -> Vec<u8> {
    let mut out = Vec::new();
    store.read_stream(id, &mut out).expect("read");
    out
}

fn ids(items: &[ItemMeta]) -> Vec<ItemId> {
    items.iter().map(|m| m.id).collect()
}

fn all_files(root: &Path) -> Vec<PathBuf> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in fs::read_dir(dir).expect("read_dir") {
            let path = entry.expect("entry").path();
            if path.is_dir() {
                stack.push(path);
            } else {
                out.push(path);
            }
        }
    }
    out
}

fn contains(haystack: &[u8], needle: &[u8]) -> bool {
    haystack.windows(needle.len()).any(|w| w == needle)
}

fn doc_request(name: &str, ocr: &str) -> ImportRequest {
    let mut r = ImportRequest::new(name, ItemType::Document, 1_700_000_000);
    r.ocr_text = Some(ocr.into());
    r.document = Some(DocumentFields {
        doc_type: "passport".into(),
        expiry_date: Some(1_900_000_000),
        masked_number: Some(mask_number("X1234567")),
        holder: None,
        number: None,
        issue_date: None,
        nationality: None,
        birth_date: None,
        date_questions: Vec::new(),
        unchecked: false,
    });
    r
}

// ---- create / unlock / lock ----

#[test]
fn create_and_unlock_with_passphrase_recovery_and_platform_key() {
    let mut f = fixture();
    assert_eq!(f.store.vault_count().expect("count"), 1);
    assert_eq!(f.store.current_vault(), Some(f.vault));

    let pk = PlatformKey::from_bytes([9; 32]);
    assert!(!f.store.has_platform_key().expect("has"));
    f.store.enroll_platform_key(&pk).expect("enrol");
    assert!(f.store.has_platform_key().expect("has"));

    f.store.lock();
    assert!(!f.store.is_unlocked());
    assert_eq!(f.store.current_vault(), None);

    assert_eq!(
        f.store.unlock_with_platform_key(&pk).expect("platform"),
        f.vault
    );
    f.store.lock();
    let typed = RecoveryPhrase::parse(&f.recovery.to_words()).expect("parse");
    assert_eq!(
        f.store
            .unlock_with_recovery_phrase(&typed)
            .expect("recovery"),
        f.vault
    );

    f.store.remove_platform_key().expect("remove");
    assert!(!f.store.has_platform_key().expect("has"));
    f.store.lock();
    assert_eq!(
        f.store.unlock_with_platform_key(&pk).unwrap_err(),
        CoreError::Decrypt
    );
}

#[test]
fn wrong_or_empty_passphrase_fails_and_stays_locked() {
    let mut f = fixture();
    f.store.lock();
    assert_eq!(f.store.unlock(b"nope").unwrap_err(), CoreError::Decrypt);
    assert_eq!(f.store.unlock(b"").unwrap_err(), CoreError::EmptyPassphrase);
    assert!(!f.store.is_unlocked());
}

#[test]
fn create_rejects_empty_reused_passphrase_and_bad_params() {
    let mut f = fixture();
    assert_eq!(
        f.store.create_vault(b"", KdfParams::TEST).unwrap_err(),
        CoreError::EmptyPassphrase
    );
    assert_eq!(
        f.store.create_vault(REAL, KdfParams::TEST).unwrap_err(),
        CoreError::PassphraseInUse
    );
    let bad = KdfParams {
        iterations: 0,
        ..KdfParams::TEST
    };
    assert_eq!(
        f.store.create_vault(DECOY, bad).unwrap_err(),
        CoreError::Kdf
    );
    assert_eq!(f.store.vault_count().expect("count"), 1);
}

#[test]
fn wrong_passphrases_cause_escalating_delays_that_survive_a_restart() {
    let mut f = fixture();
    let t = now();
    for _ in 0..5 {
        assert_eq!(
            f.store.unlock_at(b"wrong", t).unwrap_err(),
            CoreError::Decrypt
        );
    }
    // Now delayed, even for the right passphrase, and after reopening.
    let mut store = VaultStore::open(&f.root).expect("reopen");
    assert!((1..=30).contains(&store.unlock_delay()));
    assert_eq!(
        store.unlock_at(REAL, t + 29).unwrap_err(),
        CoreError::TooManyAttempts
    );
    // Being refused does not count as another failure.
    assert_eq!(store.unlock_at(REAL, t + 30).expect("unlock"), f.vault);
    assert_eq!(store.failed_attempts_before_unlock(), 5);
    assert_eq!(store.unlock_delay(), 0);

    // The count is for one unlock only.
    store.lock();
    assert_eq!(store.failed_attempts_before_unlock(), 0);
    store.unlock_at(REAL, t + 31).expect("unlock");
    assert_eq!(store.failed_attempts_before_unlock(), 0);
}

#[test]
fn recovery_phrase_and_platform_key_are_not_delayed_and_reset_the_counter() {
    let mut f = fixture();
    let pk = PlatformKey::from_bytes([9; 32]);
    f.store.enroll_platform_key(&pk).expect("enrol");
    let t = now();
    for _ in 0..6 {
        let _ = f.store.unlock_at(b"wrong", t);
    }
    assert!(f.store.unlock_delay() > 0);
    f.store.unlock_with_platform_key(&pk).expect("platform");
    assert_eq!(f.store.failed_attempts_before_unlock(), 5);
    assert_eq!(f.store.unlock_delay(), 0);

    for _ in 0..5 {
        let _ = f.store.unlock_at(b"wrong", t);
    }
    f.store
        .unlock_with_recovery_phrase(&f.recovery)
        .expect("recovery");
    assert_eq!(f.store.unlock_delay(), 0);

    // A wrong recovery phrase is not counted: it cannot be guessed.
    let other = VaultHeader::create(b"x", KdfParams::TEST, None).expect("other");
    assert_eq!(
        f.store
            .unlock_with_recovery_phrase(&other.recovery_phrase)
            .unwrap_err(),
        CoreError::Decrypt
    );
    f.store.unlock(REAL).expect("unlock");
    assert_eq!(f.store.failed_attempts_before_unlock(), 0);
}

#[test]
fn change_passphrase_after_recovery_keeps_items_and_other_slots() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"content",
        ImportRequest::new("a", ItemType::File, 1),
    );
    f.store
        .create_vault(DECOY, KdfParams::TEST)
        .expect("second vault");
    f.store
        .unlock_with_recovery_phrase(&f.recovery)
        .expect("recovery");

    assert_eq!(
        f.store
            .change_passphrase(DECOY, KdfParams::TEST)
            .unwrap_err(),
        CoreError::PassphraseInUse
    );
    assert_eq!(
        f.store.change_passphrase(b"", KdfParams::TEST).unwrap_err(),
        CoreError::EmptyPassphrase
    );
    f.store
        .change_passphrase(b"839201", KdfParams::TEST)
        .expect("change");
    // One change per proof of who is asking.
    assert_eq!(
        f.store
            .change_passphrase(b"other", KdfParams::TEST)
            .unwrap_err(),
        CoreError::NotVerified
    );
    // Setting the same one again is allowed.
    f.store.verify_passphrase(b"839201").expect("verify");
    f.store
        .change_passphrase(b"839201", KdfParams::TEST)
        .expect("same again");

    let mut store = VaultStore::open(&f.root).expect("reopen");
    assert_eq!(store.unlock(REAL).unwrap_err(), CoreError::Decrypt);
    assert_eq!(store.unlock(b"839201").expect("new"), f.vault);
    assert_eq!(read_all(&store, id), b"content");
    store
        .unlock_with_recovery_phrase(&f.recovery)
        .expect("phrase still works");
}

#[test]
fn changing_the_passphrase_needs_the_current_one() {
    let mut f = fixture();
    let new = b"839201";
    let refused = |store: &mut VaultStore| {
        assert_eq!(
            store.change_passphrase(new, KdfParams::TEST).unwrap_err(),
            CoreError::NotVerified
        );
    };
    f.store
        .create_vault(DECOY, KdfParams::TEST)
        .expect("second vault");

    // Being unlocked is not enough, however it was unlocked.
    refused(&mut f.store);
    let pk = PlatformKey::from_bytes([9; 32]);
    f.store.enroll_platform_key(&pk).expect("enrol");
    f.store.unlock_with_platform_key(&pk).expect("platform");
    refused(&mut f.store);

    // Neither is a wrong one, an empty one or another vault's.
    assert_eq!(
        f.store.verify_passphrase(b"").unwrap_err(),
        CoreError::EmptyPassphrase
    );
    for wrong in [&b"wrong"[..], DECOY] {
        assert_eq!(
            f.store.verify_passphrase(wrong).unwrap_err(),
            CoreError::Decrypt
        );
        assert!(f.store.is_unlocked());
        refused(&mut f.store);
    }

    // A wrong one takes back an earlier right one, and so does locking.
    f.store.verify_passphrase(REAL).expect("verify");
    assert!(f.store.verify_passphrase(b"wrong").is_err());
    refused(&mut f.store);
    f.store.verify_passphrase(REAL).expect("verify");
    f.store.unlock(REAL).expect("unlock");
    refused(&mut f.store);

    f.store.verify_passphrase(REAL).expect("verify");
    // Refused because another vault uses it: may pick a different one.
    assert_eq!(
        f.store
            .change_passphrase(DECOY, KdfParams::TEST)
            .unwrap_err(),
        CoreError::PassphraseInUse
    );
    f.store
        .change_passphrase(new, KdfParams::TEST)
        .expect("change");
    assert_eq!(f.store.unlock(REAL).unwrap_err(), CoreError::Decrypt);
    assert_eq!(f.store.unlock(new).expect("new"), f.vault);
    // The other ways in still work.
    f.store.unlock_with_platform_key(&pk).expect("platform");
    f.store
        .unlock_with_recovery_phrase(&f.recovery)
        .expect("recovery");
}

#[test]
fn wrong_current_passphrases_are_delayed_and_reported() {
    let mut f = fixture();
    let t = now();
    for _ in 0..5 {
        assert_eq!(
            f.store.verify_passphrase_at(b"wrong", t).unwrap_err(),
            CoreError::Decrypt
        );
    }
    assert!((1..=30).contains(&f.store.unlock_delay()));
    assert_eq!(
        f.store.verify_passphrase_at(REAL, t + 29).unwrap_err(),
        CoreError::TooManyAttempts
    );
    // Locking does not get around it.
    f.store.lock();
    assert_eq!(
        f.store.unlock_at(REAL, t + 29).unwrap_err(),
        CoreError::TooManyAttempts
    );
    f.store.unlock_at(REAL, t + 30).expect("unlock");
    assert_eq!(f.store.failed_attempts_before_unlock(), 5);

    // The right one resets the count.
    let _ = f.store.verify_passphrase_at(b"wrong", t + 31);
    f.store.verify_passphrase_at(REAL, t + 31).expect("verify");
    f.store.unlock_at(REAL, t + 32).expect("unlock");
    assert_eq!(f.store.failed_attempts_before_unlock(), 0);
}

#[test]
fn repeated_changes_are_delayed() {
    let mut f = fixture();
    for _ in 0..5 {
        f.store.verify_passphrase(REAL).expect("verify");
        f.store
            .change_passphrase(REAL, KdfParams::TEST)
            .expect("change");
    }
    assert!((1..=30).contains(&f.store.unlock_delay()));
    assert_eq!(
        f.store.verify_passphrase(REAL).unwrap_err(),
        CoreError::TooManyAttempts
    );
    f.store
        .verify_passphrase_at(REAL, now() + 31)
        .expect("after the wait");
    // Not reported as wrong attempts.
    f.store.unlock(REAL).expect("unlock");
    assert_eq!(f.store.failed_attempts_before_unlock(), 0);
}

#[test]
fn recovery_phrase_stays_unconfirmed_until_confirmed_and_can_be_renewed() {
    let f = fixture();
    assert!(!f.store.recovery_phrase_confirmed().expect("flag"));

    // Interrupted before confirming: the next unlock can issue a new phrase.
    let mut store = VaultStore::open(&f.root).expect("reopen");
    store.unlock(REAL).expect("unlock");
    assert!(!store.recovery_phrase_confirmed().expect("flag"));
    let new = store.renew_recovery_phrase().expect("renew");
    store.confirm_recovery_phrase().expect("confirm");

    let mut store = VaultStore::open(&f.root).expect("reopen");
    assert_eq!(
        store.unlock_with_recovery_phrase(&f.recovery).unwrap_err(),
        CoreError::Decrypt
    );
    store.unlock_with_recovery_phrase(&new).expect("new phrase");
    assert!(store.recovery_phrase_confirmed().expect("flag"));
    assert_eq!(store.skipped_records().expect("skipped"), 0);

    // Stopping while the first phrase is unconfirmed: asked again next time.
    let mut f = fixture();
    f.store.renew_recovery_phrase().expect("renew");
    f.store.unlock(REAL).expect("unlock");
    assert!(!f.store.recovery_phrase_confirmed().expect("flag"));
}

#[test]
fn the_old_phrase_works_until_the_new_one_is_confirmed() {
    let mut f = fixture();
    f.store.confirm_recovery_phrase().expect("confirm");
    let id = import_bytes(
        &mut f.store,
        b"kept",
        ImportRequest::new("a", ItemType::File, 0),
    );
    let opens = |phrase: &RecoveryPhrase| {
        let mut other = VaultStore::open(&f.root).expect("open");
        other.unlock_with_recovery_phrase(phrase).map(|_| ())
    };
    let renew = |store: &mut VaultStore| {
        store.verify_passphrase(REAL).expect("verify");
        store.renew_recovery_phrase().expect("renew")
    };

    // Shown, but not written down: nothing has changed, also if it stops here.
    let lost = renew(&mut f.store);
    assert_eq!(opens(&lost), Err(CoreError::Decrypt));
    assert_eq!(opens(&f.recovery), Ok(()));
    f.store.unlock(REAL).expect("locks and unlocks");
    assert_eq!(f.store.recovery_phrase_confirmed(), Ok(true));
    // What was shown before the lock can't be confirmed by accident.
    f.store.confirm_recovery_phrase().expect("confirm");
    assert_eq!(opens(&f.recovery), Ok(()));

    // Cancelled.
    let cancelled = renew(&mut f.store);
    f.store.cancel_recovery_phrase().expect("cancel");
    f.store.confirm_recovery_phrase().expect("confirm");
    assert_eq!(opens(&cancelled), Err(CoreError::Decrypt));
    assert_eq!(opens(&f.recovery), Ok(()));

    // Only the last one shown counts.
    let first = renew(&mut f.store);
    let second = renew(&mut f.store);
    f.store.confirm_recovery_phrase().expect("confirm");
    assert_eq!(opens(&f.recovery), Err(CoreError::Decrypt));
    assert_eq!(opens(&first), Err(CoreError::Decrypt));
    assert_eq!(opens(&second), Ok(()));
    f.store.unlock(REAL).expect("the passphrase stays");
    assert_eq!(read_all(&f.store, id), b"kept");
}

#[test]
fn a_new_phrase_survives_a_failed_write_and_a_passphrase_change() {
    let mut f = fixture();
    f.store.verify_passphrase(REAL).expect("verify");
    let new = f.store.renew_recovery_phrase().expect("renew");

    // The header can't be written: the old phrase stays, and a retry works.
    let header = f.store.vault_dir(f.vault).join(HEADER_FILE);
    let saved = fs::read(&header).expect("read");
    fs::remove_file(&header).expect("remove");
    fs::create_dir_all(header.join("in the way")).expect("block");
    assert!(f.store.confirm_recovery_phrase().is_err());
    assert_eq!(f.store.recovery_phrase_confirmed(), Ok(false));
    fs::remove_dir_all(&header).expect("unblock");
    fs::write(&header, saved).expect("restore");

    f.store.verify_passphrase(REAL).expect("verify");
    f.store
        .change_passphrase(b"another", KdfParams::TEST)
        .expect("change");
    f.store.confirm_recovery_phrase().expect("retry");
    f.store.unlock(b"another").expect("changed");
    assert_eq!(f.store.recovery_phrase_confirmed(), Ok(true));
    f.store.unlock_with_recovery_phrase(&new).expect("new");
    assert_eq!(
        f.store
            .unlock_with_recovery_phrase(&f.recovery)
            .unwrap_err(),
        CoreError::Decrypt
    );
}

#[test]
fn a_new_way_in_needs_the_passphrase_again() {
    let mut f = fixture();
    let pk = PlatformKey::from_bytes([9; 32]);
    let refused = |store: &mut VaultStore| {
        let had = store.has_platform_key();
        assert_eq!(store.enroll_platform_key(&pk), Err(CoreError::NotVerified));
        assert_eq!(store.has_platform_key(), had);
        assert_eq!(
            store.renew_recovery_phrase().unwrap_err(),
            CoreError::NotVerified
        );
        assert_eq!(store.recovery_phrase_confirmed(), Ok(true));
    };

    // Setup offers biometrics after the phrase is confirmed, once.
    f.store.confirm_recovery_phrase().expect("confirm");
    f.store.enroll_platform_key(&pk).expect("in setup");
    refused(&mut f.store);

    // Later, having the vault open is not enough, however it was opened.
    f.store.unlock(REAL).expect("unlock");
    refused(&mut f.store);
    f.store.unlock_with_platform_key(&pk).expect("platform");
    refused(&mut f.store);
    assert_eq!(
        f.store.verify_passphrase(b"wrong").unwrap_err(),
        CoreError::Decrypt
    );
    refused(&mut f.store);

    // The passphrase allows one of them, once.
    f.store.verify_passphrase(REAL).expect("verify");
    f.store.enroll_platform_key(&pk).expect("verified");
    refused(&mut f.store);
    f.store.verify_passphrase(REAL).expect("verify");
    f.store.renew_recovery_phrase().expect("verified");
    f.store.confirm_recovery_phrase().expect("confirm");
    refused(&mut f.store);

    // Locking forgets it.
    f.store.verify_passphrase(REAL).expect("verify");
    f.store.unlock(REAL).expect("unlock");
    refused(&mut f.store);
}

#[test]
fn camera_location_setting_is_off_until_changed_and_is_sealed() {
    let mut f = fixture();
    assert!(!f.store.camera_keeps_location().expect("setting"));
    f.store.set_camera_keeps_location(true).expect("set");
    f.store.confirm_recovery_phrase().expect("confirm");

    let mut store = VaultStore::open(&f.root).expect("reopen");
    assert_eq!(store.camera_keeps_location(), Err(CoreError::Locked));
    assert_eq!(
        store.set_camera_keeps_location(false),
        Err(CoreError::Locked)
    );
    store.unlock(REAL).expect("unlock");
    assert!(store.camera_keeps_location().expect("setting"));
    assert!(store.recovery_phrase_confirmed().expect("other setting"));
    for file in all_files(&f.root) {
        assert!(!contains(&fs::read(file).expect("read"), b"location"));
    }
}

#[test]
fn settings_from_before_the_camera_can_be_read() {
    let id = ItemId::random();
    let old = format!(
        r#"{{"v":1,"record":{{"kind":"settings","id":"{}","recovery_confirmed":true}}}}"#,
        id.to_hex()
    );
    let file: RecordFile = serde_json::from_str(&old).expect("parse");
    let Record::Settings(settings) = file.record else {
        panic!("not settings");
    };
    assert!(settings.recovery_confirmed);
    assert!(!settings.camera_keeps_location);
}

#[test]
fn set_thumbnail_replaces_the_old_one_and_survives_a_restart() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"video",
        ImportRequest::new("v.mp4", ItemType::Video, 0),
    );
    assert!(f.store.read_thumbnail(id).expect("read").is_none());
    assert_eq!(
        f.store.set_thumbnail(id, b"not an image"),
        Err(CoreError::InvalidInput)
    );
    f.store.set_thumbnail(id, &png(300, 100)).expect("set");
    f.store.set_thumbnail(id, &png(100, 300)).expect("replace");
    assert_eq!(blob_files(&f).len(), 2, "content and one thumbnail");

    f.store.lock();
    assert_eq!(
        f.store.set_thumbnail(id, &png(10, 10)),
        Err(CoreError::Locked)
    );
    f.store.unlock(REAL).expect("unlock");
    let thumbnail = f.store.read_thumbnail(id).expect("read").expect("some");
    let image = image::load_from_memory(&thumbnail).expect("decode");
    assert!(image.height() > image.width());
    assert_eq!(read_all(&f.store, id), b"video");
}

#[test]
fn pattern_opens_only_with_the_same_dots_in_the_same_order() {
    // The second one is from before the grid had 5x5 dots.
    for (pattern, wrong) in [
        (
            &b"pattern5:gfcmlqr"[..],
            [
                &b"gfcmlqr"[..], // the same letters typed as a passphrase
                b"pattern5:rqlmcfg",
                b"pattern5:gfcmlq",
                b"pattern:gfcmlqr",
            ],
        ),
        (
            b"pattern:4103678",
            [
                b"4103678", // the same digits typed as a PIN
                b"pattern:8763014",
                b"pattern:410367",
                b"pattern5:ebadghi", // the same dots, lettered
            ],
        ),
    ] {
        let mut f = fixture();
        f.store.verify_passphrase(REAL).expect("verify");
        f.store
            .change_passphrase(pattern, KdfParams::TEST)
            .expect("change");
        for wrong in wrong {
            assert_eq!(f.store.unlock_at(wrong, 0).unwrap_err(), CoreError::Decrypt);
        }
        assert_eq!(f.store.unlock_at(pattern, 0).expect("unlock"), f.vault);
    }
}

#[test]
fn vault_without_a_settings_record_counts_as_confirmed() {
    let mut f = fixture();
    let records = f
        .root
        .join(VAULTS_DIR)
        .join(f.vault.to_hex())
        .join(RECORDS_DIR);
    for entry in fs::read_dir(records).expect("records") {
        fs::remove_file(entry.expect("entry").path()).expect("remove");
    }
    f.store.unlock(REAL).expect("unlock");
    assert!(f.store.recovery_phrase_confirmed().expect("flag"));
}

#[test]
fn every_api_needs_an_unlocked_vault() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"x",
        ImportRequest::new("a", ItemType::File, 0),
    );
    let album = f.store.create_album("Trips").expect("album");
    f.store.lock();

    let s = &mut f.store;
    assert_eq!(
        s.import(&b"x"[..], ImportRequest::new("b", ItemType::File, 0))
            .unwrap_err(),
        CoreError::Locked
    );
    assert_eq!(
        s.read_stream(id, Vec::new()).unwrap_err(),
        CoreError::Locked
    );
    assert_eq!(s.read_thumbnail(id).unwrap_err(), CoreError::Locked);
    assert_eq!(s.get(id).unwrap_err(), CoreError::Locked);
    assert_eq!(
        s.list(ListFilter::default()).unwrap_err(),
        CoreError::Locked
    );
    assert_eq!(s.search("a").unwrap_err(), CoreError::Locked);
    assert_eq!(s.delete(id).unwrap_err(), CoreError::Locked);
    assert_eq!(s.set_item_album(id, None).unwrap_err(), CoreError::Locked);
    assert_eq!(s.create_album("x").unwrap_err(), CoreError::Locked);
    assert_eq!(s.rename_album(album, "x").unwrap_err(), CoreError::Locked);
    assert_eq!(s.delete_album(album).unwrap_err(), CoreError::Locked);
    assert_eq!(s.list_albums().unwrap_err(), CoreError::Locked);
    assert_eq!(s.skipped_records().unwrap_err(), CoreError::Locked);
    let pk = PlatformKey::from_bytes([1; 32]);
    assert_eq!(s.enroll_platform_key(&pk).unwrap_err(), CoreError::Locked);
    assert_eq!(s.remove_platform_key().unwrap_err(), CoreError::Locked);
    assert_eq!(s.has_platform_key().unwrap_err(), CoreError::Locked);
    assert_eq!(
        s.change_passphrase(b"new", KdfParams::TEST).unwrap_err(),
        CoreError::Locked
    );
    assert_eq!(s.verify_passphrase(REAL).unwrap_err(), CoreError::Locked);
    assert_eq!(s.renew_recovery_phrase().unwrap_err(), CoreError::Locked);
    assert_eq!(
        s.recovery_phrase_confirmed().unwrap_err(),
        CoreError::Locked
    );
    assert_eq!(s.confirm_recovery_phrase().unwrap_err(), CoreError::Locked);
    assert_eq!(s.cancel_recovery_phrase().unwrap_err(), CoreError::Locked);
    s.lock(); // locking twice is fine
}

#[test]
fn lock_unlock_cycles_keep_everything() {
    let mut f = fixture();
    let data = vec![7u8; 150_000];
    let album = f.store.create_album("Holiday").expect("album");
    let mut req = ImportRequest::new("beach.png", ItemType::Photo, 1_600_000_000);
    req.album = Some(album);
    let photo = f.store.import(&png(300, 200)[..], req).expect("photo");
    let doc = import_bytes(
        &mut f.store,
        &data,
        doc_request("Passport scan.pdf", "REPUBLIC OF EXAMPLE"),
    );

    for _ in 0..3 {
        f.store.lock();
        f.store.unlock(REAL).expect("unlock");
        assert_eq!(f.store.list(ListFilter::default()).expect("list").len(), 2);
        assert_eq!(read_all(&f.store, doc), data);
        assert!(f.store.read_thumbnail(photo).expect("thumb").is_some());
        assert_eq!(ids(&f.store.search("republic").expect("search")), [doc]);
        assert_eq!(ids(&f.store.search("beach").expect("search")), [photo]);
        assert_eq!(f.store.list_albums().expect("albums")[0].name, "Holiday");
        assert_eq!(f.store.get(photo).expect("get").album, Some(album));
        assert_eq!(f.store.skipped_records().expect("skipped"), 0);
    }
}

// ---- import / read ----

#[test]
fn import_and_read_stream_round_trip_multi_chunk() {
    let mut f = fixture();
    let data: Vec<u8> = (0..300_000u32).map(|i| (i % 251) as u8).collect();
    let id = import_bytes(
        &mut f.store,
        &data,
        ImportRequest::new("clip.mov", ItemType::Video, 5),
    );
    let meta = f.store.get(id).expect("get");
    assert_eq!(meta.size, data.len() as u64);
    assert_eq!(meta.name, "clip.mov");
    assert_eq!(meta.item_type, ItemType::Video);
    assert_eq!(
        meta.thumbnail_blob, None,
        "no video thumbnail without app help"
    );
    assert_eq!(read_all(&f.store, id), data);
    assert_eq!(f.store.read_thumbnail(id).expect("thumb"), None);
}

#[test]
fn import_empty_file() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"",
        ImportRequest::new("empty.txt", ItemType::File, 0),
    );
    assert_eq!(f.store.get(id).expect("get").size, 0);
    assert!(read_all(&f.store, id).is_empty());
}

#[test]
fn photo_import_makes_encrypted_thumbnail() {
    let mut f = fixture();
    let id = f
        .store
        .import(
            &png(800, 400)[..],
            ImportRequest::new("cat.png", ItemType::Photo, 0),
        )
        .expect("import");
    let thumb = f
        .store
        .read_thumbnail(id)
        .expect("read")
        .expect("thumbnail");
    let img = image::load_from_memory(&thumb).expect("decode");
    assert_eq!((img.width(), img.height()), (256, 128));
}

#[test]
fn app_supplied_thumbnail_is_re_encoded_as_jpeg() {
    let mut f = fixture();
    let mut req = ImportRequest::new("movie.mp4", ItemType::Video, 0);
    req.thumbnail = Some(png(640, 360));
    let id = import_bytes(&mut f.store, b"video bytes", req);
    let thumb = f
        .store
        .read_thumbnail(id)
        .expect("read")
        .expect("thumbnail");
    assert_eq!(&thumb[..2], &[0xFF, 0xD8], "re-encoded to JPEG");

    // An undecodable thumbnail is dropped rather than stored as-is.
    let mut req = ImportRequest::new("doc.pdf", ItemType::Document, 0);
    req.thumbnail = Some(b"not an image".to_vec());
    let id = import_bytes(&mut f.store, b"%PDF", req);
    assert_eq!(f.store.read_thumbnail(id).expect("read"), None);
}

#[test]
fn non_image_photo_imports_without_thumbnail() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"HEIC-ish bytes",
        ImportRequest::new("x.heic", ItemType::Photo, 0),
    );
    assert_eq!(f.store.read_thumbnail(id).expect("read"), None);
    assert_eq!(read_all(&f.store, id), b"HEIC-ish bytes");
}

#[test]
fn import_validates_name_and_album() {
    let mut f = fixture();
    assert_eq!(
        f.store
            .import(&b"x"[..], ImportRequest::new("  ", ItemType::File, 0))
            .unwrap_err(),
        CoreError::InvalidInput
    );
    let mut req = ImportRequest::new("a", ItemType::File, 0);
    req.album = Some(AlbumId::random());
    assert_eq!(
        f.store.import(&b"x"[..], req).unwrap_err(),
        CoreError::NotFound
    );
    // Failed imports leave nothing behind.
    assert!(
        fs::read_dir(f.root.join("vaults").join(f.vault.to_hex()).join("blobs"))
            .expect("blobs")
            .next()
            .is_none()
    );
}

#[test]
fn document_fields_round_trip() {
    let mut f = fixture();
    let id = import_bytes(&mut f.store, b"scan", doc_request("ID card", "NAME DOE"));
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    let doc = f.store.get(id).expect("get").document.clone().expect("doc");
    assert_eq!(doc.doc_type, "passport");
    assert_eq!(doc.expiry_date, Some(1_900_000_000));
    assert_eq!(doc.masked_number.as_deref(), Some("•••• 4567"));
}

#[test]
fn read_unknown_item_is_not_found() {
    let f = fixture();
    let missing = ItemId::random();
    assert_eq!(
        f.store.read_stream(missing, Vec::new()).unwrap_err(),
        CoreError::NotFound
    );
    assert_eq!(
        f.store.read_thumbnail(missing).unwrap_err(),
        CoreError::NotFound
    );
    assert_eq!(f.store.get(missing).unwrap_err(), CoreError::NotFound);
}

// ---- nothing readable on disk ----

#[test]
fn disk_holds_no_names_extensions_dates_or_plaintext() {
    let mut f = fixture();
    let secret_content = b"TOP-SECRET-CONTENT-0123456789";
    let mut req = doc_request("Bank_Statement_March.pdf", "ACCOUNT 99887766 BALANCE");
    req.created_at = 1_234_567_890;
    import_bytes(&mut f.store, secret_content, req);
    f.store.create_album("Finances").expect("album");
    f.store.lock();

    let needles: [&[u8]; 6] = [
        b"Bank_Statement",
        b".pdf",
        b"ACCOUNT",
        b"Finances",
        b"passport",
        secret_content,
    ];
    let fixed = SystemTime::UNIX_EPOCH + std::time::Duration::from_secs(946_684_800);
    for path in all_files(&f.root) {
        let name = path
            .file_name()
            .expect("name")
            .to_string_lossy()
            .to_string();
        assert!(
            name == "header"
                || name == "attempts"
                || (name.len() == 32 && name.chars().all(|c| c.is_ascii_hexdigit())),
            "unexpected file name {name}"
        );
        let bytes = fs::read(&path).expect("read");
        for needle in needles {
            assert!(!contains(&bytes, needle), "plaintext found in {name}");
        }
        assert!(!contains(&bytes, b"1234567890"));
        assert_eq!(
            fs::metadata(&path)
                .expect("meta")
                .modified()
                .expect("mtime"),
            fixed
        );
    }
}

// ---- delete ----

#[test]
fn delete_removes_files_index_and_list_entry() {
    let mut f = fixture();
    let keep = import_bytes(
        &mut f.store,
        b"keep",
        ImportRequest::new("keep note", ItemType::File, 1),
    );
    let gone = f
        .store
        .import(
            &png(64, 64)[..],
            ImportRequest::new("gone note.png", ItemType::Photo, 2),
        )
        .expect("import");
    let blob_dir = f.root.join("vaults").join(f.vault.to_hex()).join("blobs");
    assert_eq!(fs::read_dir(&blob_dir).expect("dir").count(), 3); // keep + gone + thumbnail

    f.store.delete(gone).expect("delete");
    assert_eq!(fs::read_dir(&blob_dir).expect("dir").count(), 1);
    assert_eq!(ids(&f.store.search("note").expect("search")), [keep]);
    assert_eq!(
        ids(&f.store.list(ListFilter::default()).expect("list")),
        [keep]
    );
    assert_eq!(f.store.delete(gone).unwrap_err(), CoreError::NotFound);

    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    assert_eq!(ids(&f.store.search("note").expect("search")), [keep]);
    assert_eq!(f.store.get(gone).unwrap_err(), CoreError::NotFound);
}

// ---- list / search ----

#[test]
fn list_filters_and_orders_newest_first() {
    let mut f = fixture();
    let album = f.store.create_album("A").expect("album");
    let old = import_bytes(
        &mut f.store,
        b"1",
        ImportRequest::new("old", ItemType::File, 100),
    );
    let mut req = ImportRequest::new("new", ItemType::Video, 300);
    req.album = Some(album);
    let new = import_bytes(&mut f.store, b"2", req);
    let mid = import_bytes(
        &mut f.store,
        b"3",
        ImportRequest::new("mid", ItemType::Document, 200),
    );

    assert_eq!(
        ids(&f.store.list(ListFilter::default()).expect("list")),
        [new, mid, old]
    );
    let in_album = ListFilter {
        album: Some(album),
        ..Default::default()
    };
    assert_eq!(ids(&f.store.list(in_album).expect("list")), [new]);
    let docs = ListFilter {
        item_type: Some(ItemType::Document),
        ..Default::default()
    };
    assert_eq!(ids(&f.store.list(docs).expect("list")), [mid]);
}

#[test]
fn search_names_ocr_and_doc_type_after_re_unlock() {
    let mut f = fixture();
    let passport = import_bytes(
        &mut f.store,
        b"p",
        doc_request("Passport_2031.pdf", "REPUBLIC OF EXAMPLE"),
    );
    let receipt = import_bytes(
        &mut f.store,
        b"r",
        ImportRequest::new("Receipt cafe.jpg", ItemType::File, 0),
    );

    f.store.lock();
    f.store.unlock(REAL).expect("unlock");

    let found = |q: &str| -> BTreeSet<ItemId> {
        f.store
            .search(q)
            .expect("search")
            .iter()
            .map(|m| m.id)
            .collect()
    };
    assert_eq!(found("pass"), BTreeSet::from([passport]));
    assert_eq!(found("passport 2031"), BTreeSet::from([passport]));
    assert_eq!(found("example"), BTreeSet::from([passport]));
    assert_eq!(found("CAFE"), BTreeSet::from([receipt]));
    assert!(found("passport cafe").is_empty());
    assert!(found("").is_empty());
}

// ---- albums ----

#[test]
fn albums_crud() {
    let mut f = fixture();
    let a = f.store.create_album("  Trips ").expect("create");
    let b = f.store.create_album("Work").expect("create");
    assert_eq!(
        f.store.create_album(" ").unwrap_err(),
        CoreError::InvalidInput
    );

    let item = import_bytes(
        &mut f.store,
        b"x",
        ImportRequest::new("ticket", ItemType::File, 0),
    );
    f.store.set_item_album(item, Some(a)).expect("move");
    assert_eq!(f.store.get(item).expect("get").album, Some(a));
    assert_eq!(
        f.store
            .set_item_album(item, Some(AlbumId::random()))
            .unwrap_err(),
        CoreError::NotFound
    );
    assert_eq!(
        f.store.set_item_album(ItemId::random(), None).unwrap_err(),
        CoreError::NotFound
    );

    f.store.rename_album(a, "Travel").expect("rename");
    assert_eq!(
        f.store.rename_album(a, "").unwrap_err(),
        CoreError::InvalidInput
    );
    assert_eq!(
        f.store.rename_album(AlbumId::random(), "x").unwrap_err(),
        CoreError::NotFound
    );

    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    let names: Vec<String> = f
        .store
        .list_albums()
        .expect("list")
        .iter()
        .map(|x| x.name.clone())
        .collect();
    assert_eq!(names.len(), 2);
    assert!(names.contains(&"Travel".to_string()) && names.contains(&"Work".to_string()));

    f.store.delete_album(a).expect("delete");
    assert_eq!(
        f.store.get(item).expect("get").album,
        None,
        "item survives, outside the album"
    );
    assert_eq!(f.store.delete_album(a).unwrap_err(), CoreError::NotFound);
    f.store.lock();
    f.store.unlock(REAL).expect("unlock");
    assert_eq!(f.store.list_albums().expect("list").len(), 1);
    assert_eq!(f.store.list_albums().expect("list")[0].id, b);
    assert_eq!(f.store.get(item).expect("get").album, None);
}

// ---- multiple vaults (decoy) ----

#[test]
fn decoy_and_real_vaults_are_independent() {
    let mut f = fixture();
    let real_item = import_bytes(
        &mut f.store,
        b"real",
        ImportRequest::new("real diary", ItemType::File, 0),
    );
    f.store.lock();

    let decoy = f.store.create_vault(DECOY, KdfParams::TEST).expect("decoy");
    assert_eq!(f.store.vault_count().expect("count"), 2);

    assert_eq!(f.store.unlock(DECOY).expect("decoy"), decoy.vault_id);
    assert!(f
        .store
        .list(ListFilter::default())
        .expect("list")
        .is_empty());
    assert!(f.store.search("diary").expect("search").is_empty());
    assert_eq!(f.store.get(real_item).unwrap_err(), CoreError::NotFound);
    let decoy_item = import_bytes(
        &mut f.store,
        b"decoy",
        ImportRequest::new("shopping list", ItemType::File, 0),
    );

    // Unlocking with the other passphrase switches vaults (and locks the first).
    assert_eq!(f.store.unlock(REAL).expect("real"), f.vault);
    assert_eq!(
        ids(&f.store.list(ListFilter::default()).expect("list")),
        [real_item]
    );
    assert_eq!(f.store.get(decoy_item).unwrap_err(), CoreError::NotFound);

    // Each recovery phrase opens only its own vault.
    assert_eq!(
        f.store
            .unlock_with_recovery_phrase(&decoy.recovery_phrase)
            .expect("r"),
        decoy.vault_id
    );
    assert_eq!(
        f.store.unlock_with_recovery_phrase(&f.recovery).expect("r"),
        f.vault
    );
}

#[test]
fn blobs_cannot_be_moved_between_vaults() {
    let mut f = fixture();
    let real_item = import_bytes(
        &mut f.store,
        b"real data",
        ImportRequest::new("r", ItemType::File, 0),
    );
    let real_blob = f.store.get(real_item).expect("get").content_blob;
    f.store.lock();
    let decoy = f.store.create_vault(DECOY, KdfParams::TEST).expect("decoy");
    f.store.unlock(DECOY).expect("unlock");
    let decoy_item = import_bytes(
        &mut f.store,
        b"decoy data",
        ImportRequest::new("d", ItemType::File, 0),
    );
    let decoy_blob = f.store.get(decoy_item).expect("get").content_blob;

    // Overwrite the decoy blob with the real vault's blob: decryption must fail.
    let vaults = f.root.join("vaults");
    fs::copy(
        vaults
            .join(f.vault.to_hex())
            .join("blobs")
            .join(real_blob.to_hex()),
        vaults
            .join(decoy.vault_id.to_hex())
            .join("blobs")
            .join(decoy_blob.to_hex()),
    )
    .expect("copy");
    assert!(f.store.read_stream(decoy_item, Vec::new()).is_err());
}

// ---- integrity and recovery from crashes ----

#[test]
fn tampered_or_swapped_records_are_skipped_and_their_blobs_kept() {
    let mut f = fixture();
    let a = import_bytes(
        &mut f.store,
        b"a",
        ImportRequest::new("alpha", ItemType::File, 0),
    );
    let b = import_bytes(
        &mut f.store,
        b"b",
        ImportRequest::new("beta", ItemType::File, 0),
    );
    f.store.lock();

    let vault_dir = f.root.join("vaults").join(f.vault.to_hex());
    let records = vault_dir.join("records");
    // Swap the two record files: AAD binds each record to its file name.
    let (pa, pb) = (records.join(a.to_hex()), records.join(b.to_hex()));
    let (ra, rb) = (fs::read(&pa).expect("a"), fs::read(&pb).expect("b"));
    fs::write(&pa, &rb).expect("write");
    fs::write(&pb, &ra).expect("write");

    f.store.unlock(REAL).expect("unlock still works");
    assert_eq!(f.store.skipped_records().expect("skipped"), 2);
    assert!(f
        .store
        .list(ListFilter::default())
        .expect("list")
        .is_empty());
    // Blobs are not garbage-collected while records are unreadable.
    assert_eq!(
        fs::read_dir(vault_dir.join("blobs")).expect("dir").count(),
        2
    );
}

#[test]
fn orphan_blobs_and_temp_files_are_removed_on_unlock() {
    let mut f = fixture();
    let keep = import_bytes(
        &mut f.store,
        b"keep",
        ImportRequest::new("keep", ItemType::File, 0),
    );
    f.store.lock();

    let vault_dir = f.root.join("vaults").join(f.vault.to_hex());
    let orphan = vault_dir.join("blobs").join(BlobId::random().to_hex());
    let tmp_blob = vault_dir
        .join("blobs")
        .join(format!("{}.tmp", BlobId::random().to_hex()));
    let tmp_record = vault_dir
        .join("records")
        .join(format!("{}.tmp", ItemId::random().to_hex()));
    for p in [&orphan, &tmp_blob, &tmp_record] {
        fs::write(p, b"leftover").expect("write");
    }

    f.store.unlock(REAL).expect("unlock");
    assert!(!orphan.exists() && !tmp_blob.exists() && !tmp_record.exists());
    assert_eq!(read_all(&f.store, keep), b"keep");
}

#[test]
fn unreadable_vault_directories_are_ignored() {
    let mut f = fixture();
    f.store.lock();
    fs::create_dir(f.root.join("vaults").join("not-a-vault")).expect("dir");
    let broken = f.root.join("vaults").join(VaultId::random().to_hex());
    fs::create_dir(&broken).expect("dir");
    fs::write(broken.join("header"), b"garbage").expect("write");
    assert_eq!(f.store.vault_count().expect("count"), 1);
    assert_eq!(f.store.unlock(REAL).expect("unlock"), f.vault);
}

#[test]
fn reopening_the_store_sees_existing_vaults() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"persist",
        ImportRequest::new("p", ItemType::File, 0),
    );
    drop(f.store);
    let mut store = VaultStore::open(&f.root).expect("reopen");
    assert!(!store.is_unlocked());
    store.unlock(REAL).expect("unlock");
    let mut out = Vec::new();
    store.read_stream(id, &mut out).expect("read");
    assert_eq!(out, b"persist");
}

#[test]
fn mask_number_keeps_last_four() {
    assert_eq!(mask_number("AB 1234 5678"), "•••• 5678");
    assert_eq!(mask_number("1234"), "••••");
    assert_eq!(mask_number(""), "••••");
}

#[test]
fn debug_output_hides_names() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        b"x",
        doc_request("Secret Name.pdf", "hidden text"),
    );
    let shown = format!("{:?} {:?}", f.store.get(id).expect("get"), f.store);
    assert!(!shown.contains("Secret") && !shown.contains("hidden") && !shown.contains("4567"));
}

// ---- playback, verify, interrupted imports ----

fn blob_files(f: &Fixture) -> Vec<PathBuf> {
    fs::read_dir(f.store.vault_dir(f.vault).join(BLOBS_DIR))
        .expect("blobs")
        .map(|e| e.expect("entry").path())
        .collect()
}

#[test]
fn read_at_seeks_and_stops_on_lock_and_delete() {
    let mut f = fixture();
    let data: Vec<u8> = (0..200_000u32).map(|i| (i % 251) as u8).collect();
    let mut import = |name: &str, data: &[u8]| {
        import_bytes(
            &mut f.store,
            data,
            ImportRequest::new(name, ItemType::Video, 0),
        )
    };
    let id = import("a.mp4", &data);
    let other = import("b.mp4", b"other");

    let mut buf = vec![0u8; 1000];
    for offset in [199_500usize, 0, 65_000, 131_072] {
        let n = f.store.read_at(id, offset as u64, &mut buf).expect("read");
        assert_eq!(buf[..n], data[offset..(offset + 1000).min(data.len())]);
    }
    assert_eq!(f.store.read_at(id, 200_000, &mut buf).expect("end"), 0);
    // Switching items reads the right one.
    assert_eq!(f.store.read_at(other, 0, &mut buf).expect("other"), 5);
    assert_eq!(&buf[..5], b"other");
    assert_eq!(f.store.read_at(id, 0, &mut buf).expect("back"), 1000);
    assert_eq!(buf, data[..1000]);

    f.store.delete(id).expect("delete");
    assert_eq!(
        f.store.read_at(id, 0, &mut buf).unwrap_err(),
        CoreError::NotFound
    );
    f.store.lock();
    assert_eq!(
        f.store.read_at(other, 0, &mut buf).unwrap_err(),
        CoreError::Locked
    );
}

#[test]
fn verify_catches_a_damaged_copy() {
    let mut f = fixture();
    let id = import_bytes(
        &mut f.store,
        &[7; 200_000],
        ImportRequest::new("a.mp4", ItemType::Video, 0),
    );
    f.store.verify(id, std::io::sink()).expect("intact");
    let blob = blob_files(&f).remove(0);
    let mut sealed = fs::read(&blob).expect("read");
    sealed[100_000] ^= 1;
    fs::write(&blob, sealed).expect("write");
    assert_eq!(
        f.store.verify(id, std::io::sink()).unwrap_err(),
        CoreError::Decrypt
    );
}

#[test]
fn failed_or_dropped_import_leaves_no_files() {
    struct FailsAfter(usize);
    impl Read for FailsAfter {
        fn read(&mut self, buf: &mut [u8]) -> std::io::Result<usize> {
            if self.0 == 0 {
                return Err(std::io::ErrorKind::BrokenPipe.into());
            }
            let n = buf.len().min(self.0);
            self.0 -= n;
            Ok(n)
        }
    }
    let f = fixture();
    let request = || {
        let mut r = ImportRequest::new("a.mp4", ItemType::Video, 0);
        r.thumbnail = Some(png(40, 30));
        r
    };
    assert_eq!(
        f.store
            .prepare_import(FailsAfter(200_000), request())
            .unwrap_err(),
        CoreError::Io(std::io::ErrorKind::BrokenPipe)
    );
    assert_eq!(blob_files(&f), Vec::<PathBuf>::new());

    let prepared = f
        .store
        .prepare_import(&b"video"[..], request())
        .expect("prepare");
    assert_eq!(blob_files(&f).len(), 2);
    assert!(f
        .store
        .list(ListFilter::default())
        .expect("list")
        .is_empty());
    drop(prepared);
    assert_eq!(blob_files(&f), Vec::<PathBuf>::new());
}

#[test]
fn import_prepared_before_a_lock_cannot_be_committed_after_it() {
    let mut f = fixture();
    let request = || ImportRequest::new("a.mp4", ItemType::Video, 0);
    let prepared = f
        .store
        .prepare_import(&b"video"[..], request())
        .expect("prepare");
    f.store.lock();
    f.store.unlock(REAL).expect("unlock again");
    assert_eq!(
        f.store.commit_import(prepared).unwrap_err(),
        CoreError::Locked
    );
    assert_eq!(blob_files(&f), Vec::<PathBuf>::new());

    let prepared = f
        .store
        .prepare_import(&b"video"[..], request())
        .expect("prepare");
    let id = f.store.commit_import(prepared).expect("commit");
    assert_eq!(read_all(&f.store, id), b"video");
}
