use std::fs;
use std::path::{Path, PathBuf};
use std::time::Instant;

use tempfile::TempDir;

use super::thumbnail::tests::png;
use super::*;
use crate::backup::{self, Remote, RemoteError, RemoteFile};

const REAL: &[u8] = b"real vault passphrase";
const DECOY: &[u8] = b"decoy vault passphrase";
const OTHER: &[u8] = b"some other passphrase";

struct Fixture {
    dir: TempDir,
    store: VaultStore,
    real: VaultId,
}

/// A store with one vault (passphrase `REAL`), unlocked.
fn fixture() -> Fixture {
    let dir = tempfile::tempdir().expect("tempdir");
    let mut store = VaultStore::open(dir.path()).expect("open");
    store.create_vault(REAL, KdfParams::TEST).expect("create");
    let real = store.unlock(REAL).expect("unlock");
    store.confirm_recovery_phrase().expect("confirm");
    Fixture { dir, store, real }
}

/// The same, with a decoy (passphrase `DECOY`). The real vault is open.
fn with_decoy() -> (Fixture, RecoveryPhrase) {
    let mut f = fixture();
    let phrase = add_decoy(&mut f.store, REAL, DECOY).expect("decoy");
    (f, phrase)
}

fn add_decoy(store: &mut VaultStore, current: &[u8], new: &[u8]) -> Result<RecoveryPhrase> {
    store.verify_passphrase(current)?;
    store.create_decoy(new, KdfParams::TEST)
}

fn import(store: &mut VaultStore, name: &str, data: &[u8]) -> ItemId {
    let request = ImportRequest::new(name, ItemType::File, 1_700_000_000);
    store.import(data, request).expect("import")
}

fn names(items: &[ItemMeta]) -> Vec<String> {
    items.iter().map(|m| m.name.clone()).collect()
}

fn files(dir: &Path) -> Vec<PathBuf> {
    let entries = fs::read_dir(dir).expect("read_dir");
    entries.map(|e| e.expect("entry").path()).collect()
}

fn size(path: &Path) -> u64 {
    fs::metadata(path).expect("metadata").len()
}

#[test]
fn the_vaults_cannot_see_each_others_items() {
    let (mut f, _) = with_decoy();
    let secret = import(&mut f.store, "divorce papers.pdf", b"secret");
    let album = f.store.create_album("Lawyer").expect("album");

    let decoy = f.store.unlock(DECOY).expect("decoy");
    assert_ne!(decoy, f.real);
    let all = ListFilter::default();
    assert!(f.store.list(all).expect("list").is_empty());
    assert!(f.store.list_albums().expect("albums").is_empty());
    assert!(f.store.search("divorce").expect("search").is_empty());
    // Not even with the ids.
    assert_eq!(f.store.get(secret).unwrap_err(), CoreError::NotFound);
    assert_eq!(
        f.store.verify(secret, std::io::sink()).unwrap_err(),
        CoreError::NotFound
    );
    assert_eq!(
        f.store.read_at(secret, 0, &mut [0; 4]).unwrap_err(),
        CoreError::NotFound
    );
    assert_eq!(
        f.store.read_thumbnail(secret).unwrap_err(),
        CoreError::NotFound
    );
    assert_eq!(f.store.delete(secret).unwrap_err(), CoreError::NotFound);
    assert_eq!(
        f.store.rename_album(album, "x").unwrap_err(),
        CoreError::NotFound
    );
    let holiday = import(&mut f.store, "beach.jpg", b"harmless");
    assert_eq!(
        f.store.set_item_album(holiday, Some(album)).unwrap_err(),
        CoreError::NotFound
    );

    assert_eq!(f.store.unlock(REAL).expect("real"), f.real);
    assert_eq!(
        names(&f.store.list(all).expect("list")),
        ["divorce papers.pdf"]
    );
    assert!(f.store.search("beach").expect("search").is_empty());
    assert_eq!(f.store.get(holiday).unwrap_err(), CoreError::NotFound);
}

#[test]
fn inside_the_decoy_nothing_says_so() {
    let (mut f, phrase) = with_decoy();
    assert!(f.store.has_decoy().expect("has"));
    let words = f.store.unlock_with_recovery_phrase(&phrase).expect("words");
    assert_eq!(f.store.unlock(DECOY).expect("decoy"), words);
    // It looks like a vault whose owner has no decoy and finished setup.
    assert!(!f.store.has_decoy().expect("has"));
    assert!(f.store.recovery_phrase_confirmed().expect("confirmed"));
    assert!(!f.store.has_platform_key().expect("platform"));
    assert_eq!(f.store.backup_status().expect("backup"), None);

    // Making one from in here works too, and doesn't touch the others.
    add_decoy(&mut f.store, DECOY, OTHER).expect("decoy of the decoy");
    f.store.unlock(OTHER).expect("third");
    assert!(!f.store.has_decoy().expect("has"));
    f.store.unlock(DECOY).expect("decoy");
    f.store.remove_decoy().expect("remove");
    assert_eq!(f.store.unlock(OTHER).unwrap_err(), CoreError::Decrypt);
    f.store.unlock(REAL).expect("real");
    assert!(f.store.has_decoy().expect("has"));
}

#[test]
fn creating_a_decoy_needs_the_current_passphrase_and_a_new_one() {
    let mut f = fixture();
    let create =
        |store: &mut VaultStore, p: &[u8]| store.create_decoy(p, KdfParams::TEST).map(|_| ());
    assert_eq!(create(&mut f.store, DECOY), Err(CoreError::NotVerified));
    assert_eq!(create(&mut f.store, b""), Err(CoreError::EmptyPassphrase));
    f.store.verify_passphrase(REAL).expect("verify");
    assert_eq!(create(&mut f.store, REAL), Err(CoreError::PassphraseInUse));
    assert!(!f.store.has_decoy().expect("has"));
    assert_eq!(f.store.vault_count(), Ok(1));
    // Refusing it doesn't use up the check.
    create(&mut f.store, DECOY).expect("decoy");
    assert!(f.store.is_unlocked());
    assert_eq!(f.store.current_vault(), Some(f.real));

    f.store.verify_passphrase(REAL).expect("verify");
    assert_eq!(create(&mut f.store, OTHER), Err(CoreError::InvalidInput));
    f.store.lock();
    assert_eq!(create(&mut f.store, OTHER), Err(CoreError::Locked));
    assert_eq!(f.store.has_decoy(), Err(CoreError::Locked));
    assert_eq!(f.store.remove_decoy(), Err(CoreError::Locked));
}

/// From inside a decoy, creating one tests a guess at the real passphrase.
#[test]
fn guessing_by_creating_decoys_is_delayed() {
    let mut f = fixture();
    for i in 0..5 {
        add_decoy(&mut f.store, REAL, format!("guess number {i}").as_bytes()).expect("decoy");
        f.store.remove_decoy().expect("remove");
    }
    assert!(f.store.unlock_delay() > 0);
    assert_eq!(
        f.store.verify_passphrase(REAL),
        Err(CoreError::TooManyAttempts)
    );
}

#[test]
fn a_vault_with_a_decoy_shows_nothing_while_locked() {
    let mut f = fixture();
    let on = ExpirySettings {
        remind: true,
        days_before: vec![60, 1],
        widget: ExpiryWidget::Names,
    };
    f.store.set_expiry_settings(on.clone()).expect("turn on");
    add_decoy(&mut f.store, REAL, DECOY).expect("decoy");
    let off = f.store.expiry_settings().expect("settings");
    assert!(!off.is_on());
    assert_eq!(off.days_before, [60, 1], "the choice is kept");
    assert_eq!(
        f.store.set_expiry_settings(on.clone()),
        Err(CoreError::InvalidInput)
    );
    f.store.set_expiry_settings(off).expect("still off");

    // The decoy starts like any new vault, and can have them.
    f.store.unlock(DECOY).expect("decoy");
    let fresh = f.store.expiry_settings().expect("settings");
    assert_eq!(fresh, ExpirySettings::default());
    f.store.set_expiry_settings(on.clone()).expect("in decoy");

    f.store.unlock(REAL).expect("real");
    f.store.remove_decoy().expect("remove");
    assert!(!f.store.expiry_settings().expect("settings").is_on());
    f.store.set_expiry_settings(on).expect("allowed again");
}

#[test]
fn a_vault_with_a_decoy_has_no_biometric_unlock() {
    let mut f = fixture();
    let key = || PlatformKey::from_bytes([7; 32]);
    f.store.enroll_platform_key(&key()).expect("enrol");
    add_decoy(&mut f.store, REAL, DECOY).expect("decoy");
    assert!(!f.store.has_platform_key().expect("has"));
    assert_eq!(
        f.store.unlock_with_platform_key(&key()).unwrap_err(),
        CoreError::Decrypt
    );

    f.store.unlock(REAL).expect("real");
    assert_eq!(
        f.store.enroll_platform_key(&key()),
        Err(CoreError::InvalidInput)
    );
    let decoy = f.store.unlock(DECOY).expect("decoy");
    f.store.verify_passphrase(DECOY).expect("verify");
    f.store
        .enroll_platform_key(&key())
        .expect("enrol in the decoy");
    assert_eq!(f.store.unlock_with_platform_key(&key()), Ok(decoy));

    f.store.unlock(REAL).expect("real");
    f.store.remove_decoy().expect("remove");
    f.store.verify_passphrase(REAL).expect("verify");
    f.store.enroll_platform_key(&key()).expect("enrol again");
}

#[test]
fn removing_the_decoy_deletes_only_the_decoy() {
    let (mut f, phrase) = with_decoy();
    let kept = import(&mut f.store, "kept", b"kept");
    f.store.unlock(DECOY).expect("decoy");
    import(&mut f.store, "gone", b"gone");
    f.store.unlock(REAL).expect("real");
    f.store.remove_decoy().expect("remove");
    f.store.remove_decoy().expect("nothing left to remove");

    assert!(!f.store.has_decoy().expect("has"));
    assert_eq!(files(&f.dir.path().join(VAULTS_DIR)).len(), 1);
    assert_eq!(
        f.store.unlock_with_recovery_phrase(&phrase).unwrap_err(),
        CoreError::Decrypt
    );
    assert_eq!(f.store.unlock(DECOY).unwrap_err(), CoreError::Decrypt);
    f.store.unlock(REAL).expect("real");
    f.store.verify(kept, std::io::sink()).expect("intact");
    // The passphrase is free again.
    add_decoy(&mut f.store, REAL, DECOY).expect("new decoy");
}

/// A restored backup still names the decoy, but only this phone had it.
#[test]
fn a_link_to_a_missing_decoy_counts_as_none() {
    let (mut f, _) = with_decoy();
    let gone = f
        .store
        .session()
        .expect("open")
        .settings
        .decoy
        .expect("link");
    fs::remove_dir_all(f.store.vault_dir(gone)).expect("remove");
    assert!(!f.store.has_decoy().expect("has"));
    add_decoy(&mut f.store, REAL, DECOY).expect("new decoy");
    assert!(f.store.has_decoy().expect("has"));
}

#[test]
fn removing_a_backed_up_decoy_deletes_its_backup_too() {
    let (mut f, _) = with_decoy();
    let mut remote = FakeRemote::default();
    f.store.enable_backup(false).expect("on");
    let decoy = f.store.unlock(DECOY).expect("decoy");
    import(&mut f.store, "photo", b"photo");
    f.store.enable_backup(false).expect("on");
    f.store.unlock(REAL).expect("real");
    let root = f.dir.path();
    backup::run(root, false, &mut remote).expect("run");
    let of = |remote: &FakeRemote, id: VaultId| {
        remote
            .0
            .iter()
            .filter(|(n, _)| n.starts_with(&id.to_hex()))
            .count()
    };
    assert!(of(&remote, decoy) > 1);
    let real_files = of(&remote, f.real);

    f.store.remove_decoy().expect("remove");
    assert!(!f.store.has_decoy().expect("has"));
    assert_eq!(f.store.vault_count(), Ok(1));
    assert!(backup::pending(root).expect("pending"));
    backup::run(root, false, &mut remote).expect("run");
    assert_eq!(of(&remote, decoy), 0);
    assert!(of(&remote, f.real) >= real_files);
    assert!(!f.store.vault_dir(decoy).exists());
    assert!(f.store.vault_dir(f.real).exists());
}

#[test]
fn both_vaults_take_as_long_to_open() {
    let (mut f, _) = with_decoy();
    for i in 0..50 {
        import(&mut f.store, &format!("item {i}"), b"x");
    }
    for passphrase in [REAL, DECOY] {
        let started = Instant::now();
        f.store.unlock(passphrase).expect("unlock");
        assert!(started.elapsed() >= MIN_LOAD_TIME);
    }
}

#[test]
fn file_sizes_do_not_tell_the_vaults_apart() {
    let (mut f, _) = with_decoy();
    let real_dir = f.store.vault_dir(f.real);
    let photo = |store: &mut VaultStore, w, h, name: &str| {
        let request = ImportRequest::new(name, ItemType::Photo, 0);
        store.import(&png(w, h)[..], request).expect("import")
    };
    // Different content, names and thumbnails, of roughly the same size.
    import(&mut f.store, "a", &[1; 100_000]);
    let id = photo(&mut f.store, 300, 200, "a much longer file name.png");
    assert_eq!(
        f.store.get(id).expect("get").size,
        png(300, 200).len() as u64
    );
    let decoy = f.store.unlock(DECOY).expect("decoy");
    let decoy_dir = f.store.vault_dir(decoy);
    import(&mut f.store, "holiday plans", &[2; 99_000]);
    photo(&mut f.store, 280, 220, "b.png");

    for part in [RECORDS_DIR, BLOBS_DIR] {
        let sizes = |dir: &Path| {
            let mut sizes: Vec<u64> = files(&dir.join(part)).iter().map(|p| size(p)).collect();
            sizes.sort_unstable();
            sizes
        };
        assert_eq!(sizes(&real_dir), sizes(&decoy_dir));
    }
    // The same goes for the settings records, though only one has a decoy.
    assert_eq!(
        size(&real_dir.join(HEADER_FILE)),
        size(&decoy_dir.join(HEADER_FILE))
    );
}

#[test]
fn padding_never_shows_in_what_is_read() {
    let mut f = fixture();
    for len in [
        0usize,
        1,
        16 * 1024 - 1,
        16 * 1024,
        16 * 1024 + 1,
        65_536,
        200_001,
    ] {
        // Ends in zeros, like the padding.
        let mut data = vec![9u8; len];
        let tail = len.saturating_sub(5);
        data[tail..].fill(0);
        let id = import(&mut f.store, "x", &data);
        assert_eq!(f.store.get(id).expect("get").size, len as u64);
        let mut out = Vec::new();
        assert_eq!(f.store.read_stream(id, &mut out), Ok(len as u64));
        assert!(out == data, "{len}");
        let mut buf = vec![1; len + 100];
        assert_eq!(f.store.read_at(id, 0, &mut buf), Ok(len));
        assert!(buf[..len] == data[..]);
        assert_eq!(f.store.read_at(id, len as u64, &mut buf), Ok(0));
        assert_eq!(f.store.read_at(id, u64::MAX, &mut buf), Ok(0));
        f.store.verify(id, std::io::sink()).expect("verify");
    }
    let request = ImportRequest::new("p", ItemType::Photo, 0);
    let id = f.store.import(&png(40, 30)[..], request).expect("import");
    let jpeg = f.store.read_thumbnail(id).expect("read").expect("some");
    assert_eq!(
        jpeg[jpeg.len() - 2..],
        [0xff, 0xd9],
        "ends where the JPEG ends"
    );
}

/// Blobs and records from before padding.
#[test]
fn unpadded_items_can_still_be_read_and_short_ones_fail() {
    let mut f = fixture();
    let id = import(&mut f.store, "old", b"0123456789");
    let session = f.store.session().expect("open");
    let blob = f.store.get(id).expect("get").content_blob;
    let rewrite = |data: &[u8]| {
        let sealed = crate::encrypt_bytes(&session.master_key, &session.blob_file_id(blob), data);
        fs::write(session.blob_path(blob), sealed.expect("seal")).expect("write");
    };
    rewrite(b"0123456789");
    let mut out = Vec::new();
    f.store.read_stream(id, &mut out).expect("read");
    assert_eq!(out, b"0123456789");
    rewrite(b"012345678");
    assert_eq!(f.store.verify(id, std::io::sink()), Err(CoreError::Decrypt));

    let old = format!(
        r#"{{"id":"{0}","item_type":"photo","name":"n","album":null,"created_at":1,"size":2,"content_blob":"{0}","thumbnail_blob":"{0}","document":null,"ocr_text":null}}"#,
        id.to_hex()
    );
    let meta: ItemMeta = serde_json::from_str(&old).expect("parse");
    assert_eq!(meta.thumbnail_size, None);
    assert!(meta.pages.is_empty());
}

/// Backup storage in memory: names and sizes.
#[derive(Default)]
struct FakeRemote(Vec<(String, u64)>);

impl Remote for FakeRemote {
    fn list(&mut self) -> std::result::Result<Vec<RemoteFile>, RemoteError> {
        let files = self.0.iter().map(|(name, size)| RemoteFile {
            id: name.clone(),
            name: name.clone(),
            size: *size,
        });
        Ok(files.collect())
    }
    fn upload(&mut self, name: &str, path: &Path) -> std::result::Result<(), RemoteError> {
        self.0.push((name.into(), size(path)));
        Ok(())
    }
    fn download(&mut self, _: &str, _: &Path, _: u64) -> std::result::Result<(), RemoteError> {
        Err(RemoteError::Failed)
    }
    fn delete(&mut self, id: &str) -> std::result::Result<(), RemoteError> {
        self.0.retain(|(name, _)| name != id);
        Ok(())
    }
}

#[test]
fn the_search_index_does_not_slow_down_unlocking() {
    let mut f = fixture();
    let old = import(&mut f.store, "tax 2024", b"x");
    f.store.unlock(REAL).expect("unlock");
    assert!(f.store.session().expect("open").index.get().is_none());

    // Changes before the first search are found, and so are later ones.
    import(&mut f.store, "tax 2025", b"x");
    assert_eq!(f.store.search("tax").expect("search").len(), 2);
    import(&mut f.store, "tax 2026", b"x");
    f.store.delete(old).expect("delete");
    let mut found = names(&f.store.search("tax").expect("search"));
    found.sort();
    assert_eq!(found, ["tax 2025", "tax 2026"]);
}

#[test]
fn new_recovery_phrases_stay_in_their_vault() {
    let (mut f, decoy_words) = with_decoy();
    f.store.verify_passphrase(REAL).expect("verify");
    let real_words = f.store.renew_recovery_phrase().expect("renew");
    f.store.confirm_recovery_phrase().expect("confirm");

    // Stopping halfway in the decoy doesn't make it ask about its phrase.
    let decoy = f.store.unlock(DECOY).expect("decoy");
    f.store.verify_passphrase(DECOY).expect("verify");
    f.store.renew_recovery_phrase().expect("renew");
    f.store.unlock(DECOY).expect("decoy");
    assert_eq!(f.store.recovery_phrase_confirmed(), Ok(true));
    assert_eq!(
        f.store.unlock_with_recovery_phrase(&decoy_words),
        Ok(decoy),
        "the old one still works"
    );

    f.store.verify_passphrase(DECOY).expect("verify");
    let new_words = f.store.renew_recovery_phrase().expect("renew");
    f.store.confirm_recovery_phrase().expect("confirm");
    assert_eq!(f.store.unlock_with_recovery_phrase(&new_words), Ok(decoy));
    assert_eq!(f.store.unlock_with_recovery_phrase(&real_words), Ok(f.real));
    assert_eq!(
        f.store.unlock_with_recovery_phrase(&decoy_words),
        Err(CoreError::Decrypt)
    );
}
