use std::fs;
use std::path::PathBuf;
use std::sync::Arc;

use tempfile::TempDir;

use super::files::{BackupDir, HeadName};
use super::*;
use crate::device_key::tests::FakeDevice;
use crate::error::{CoreError, Result};
use crate::recovery::RecoveryPhrase;
use crate::store::{ImportRequest, ItemId, ItemType, ListFilter, VaultId};
use crate::{KdfParams, PlatformKey, VaultStore};

const PASS: &[u8] = b"correct horse battery staple";

/// Backup storage in memory.
#[derive(Default, Clone)]
struct Fake {
    files: Vec<(RemoteFile, Vec<u8>)>,
    next_id: u32,
    uploads: Vec<String>,
    downloads: usize,
    /// Fail with this once so many more uploads or downloads have worked.
    fail_after: Option<(usize, RemoteError)>,
    /// Called with the path before each upload.
    before_upload: Option<fn(&Path)>,
    progress: Vec<(u64, u64)>,
}

impl Fake {
    fn step(&mut self) -> std::result::Result<(), RemoteError> {
        match &mut self.fail_after {
            Some((0, e)) => Err(*e),
            Some((n, _)) => {
                *n -= 1;
                Ok(())
            }
            None => Ok(()),
        }
    }

    fn names(&self) -> Vec<&str> {
        self.files.iter().map(|(f, _)| f.name.as_str()).collect()
    }

    fn put(&mut self, name: &str, data: Vec<u8>) {
        self.next_id += 1;
        let file = RemoteFile {
            id: format!("id{}", self.next_id),
            name: name.to_owned(),
            size: data.len() as u64,
        };
        self.files.push((file, data));
    }

    fn head(&mut self) -> &mut (RemoteFile, Vec<u8>) {
        self.files
            .iter_mut()
            .find(|(f, _)| f.name.contains("-h-"))
            .expect("head")
    }

    fn blobs(&mut self) -> Vec<&mut (RemoteFile, Vec<u8>)> {
        self.files
            .iter_mut()
            .filter(|(f, _)| f.name.contains("-b-"))
            .collect()
    }
}

impl Remote for Fake {
    fn list(&mut self) -> std::result::Result<Vec<RemoteFile>, RemoteError> {
        if let Some((0, e)) = self.fail_after {
            return Err(e);
        }
        Ok(self.files.iter().map(|(f, _)| f.clone()).collect())
    }

    fn upload(&mut self, name: &str, path: &Path) -> std::result::Result<(), RemoteError> {
        self.step()?;
        if let Some(hook) = self.before_upload {
            hook(path);
        }
        self.uploads.push(name.to_owned());
        // A file deleted under our hands: whatever could still be read.
        self.put(name, fs::read(path).unwrap_or_default());
        Ok(())
    }

    fn download(
        &mut self,
        id: &str,
        path: &Path,
        max: u64,
    ) -> std::result::Result<(), RemoteError> {
        self.step()?;
        self.downloads += 1;
        let (_, data) = self
            .files
            .iter()
            .find(|(f, _)| f.id == id)
            .ok_or(RemoteError::Failed)?;
        if data.len() as u64 > max {
            return Err(RemoteError::Failed);
        }
        fs::write(path, data).map_err(|_| RemoteError::Failed)
    }

    fn delete(&mut self, id: &str) -> std::result::Result<(), RemoteError> {
        self.files.retain(|(f, _)| f.id != id);
        Ok(())
    }

    fn progress(&mut self, done: u64, total: u64) {
        self.progress.push((done, total));
    }
}

struct Phone {
    _dir: TempDir,
    root: PathBuf,
    store: VaultStore,
}

fn phone() -> Phone {
    let dir = tempfile::tempdir().expect("tempdir");
    let root = dir.path().to_path_buf();
    let store = VaultStore::open(&root).expect("open");
    Phone {
        _dir: dir,
        root,
        store,
    }
}

impl Phone {
    fn add(&mut self, name: &str, data: &[u8]) -> ItemId {
        let request = ImportRequest::new(name, ItemType::File, 1_700_000_000);
        self.store.import(data, request).expect("import")
    }

    fn run(&self, remote: &mut Fake) -> Result<RunReport> {
        run(&self.root, false, remote)
    }

    /// Locks (which seals the head), uploads, and opens the vault again.
    fn back_up(&mut self, remote: &mut Fake) -> RunReport {
        self.store.lock();
        let report = self.run(remote).expect("run");
        self.store.unlock(PASS).expect("unlock");
        report
    }

    fn status(&self) -> BackupStatus {
        self.store.backup_status().expect("status").expect("on")
    }

    fn problem(&self) -> Option<BackupProblem> {
        self.status().problem
    }

    fn read(&self, id: ItemId) -> Vec<u8> {
        let mut out = Vec::new();
        self.store.read_stream(id, &mut out).expect("read");
        out
    }

    fn vault_dir(&self) -> PathBuf {
        let id = self.store.current_vault().expect("open vault");
        self.root.join("vaults").join(id.to_hex())
    }

    fn restore(&mut self, remote: &mut Fake, secret: RestoreSecret<'_>) -> Result<VaultId> {
        fetch_heads(&self.root, remote)?;
        let mut opened = self.store.open_backup(secret)?;
        opened.download(remote)?;
        self.store.finish_restore(opened, false, true)
    }
}

/// A phone with an open vault, backup on, and its recovery phrase.
fn backed_up() -> (Phone, RecoveryPhrase) {
    let mut p = phone();
    let created = p.store.create_vault(PASS, KdfParams::TEST).expect("create");
    p.store.unlock(PASS).expect("unlock");
    p.store.enable_backup(true).expect("enable");
    (p, created.recovery_phrase)
}

const DONE: RunReport = RunReport {
    completed: 1,
    stale: 0,
    blocked: 0,
};

#[test]
fn restores_with_recovery_phrase_and_asks_for_no_passphrase() {
    let (mut old, words) = backed_up();
    let a = old.add("a.pdf", b"first");
    let b = old.add("b.pdf", &vec![7; 200_000]);
    let album = old.store.create_album("Trips").expect("album");
    old.store.set_item_album(b, Some(album)).expect("move");
    old.store.set_camera_keeps_location(true).expect("setting");
    let mut remote = Fake::default();
    assert_eq!(old.back_up(&mut remote), DONE);

    let mut new = phone();
    let vault = new
        .restore(&mut remote, RestoreSecret::Recovery(&words))
        .expect("restore");
    assert_eq!(new.store.current_vault(), Some(vault));
    assert_eq!(new.store.current_vault(), old.store.current_vault());
    for id in [a, b] {
        assert_eq!(new.store.get(id), old.store.get(id));
        assert_eq!(new.read(id), old.read(id));
    }
    assert_eq!(new.store.list_albums(), old.store.list_albums());
    assert_eq!(new.store.camera_keeps_location(), Ok(true));
    assert_eq!(new.store.recovery_phrase_confirmed(), Ok(true));
    assert_eq!(new.store.search("a.pdf").expect("search").len(), 1);
    assert!(!new.root.join("restoring").exists());

    // The passphrase wasn't in the backup, so a new one can be set.
    new.store
        .change_passphrase(b"another passphrase", KdfParams::TEST)
        .expect("new passphrase");
    new.store.lock();
    new.store.unlock(b"another passphrase").expect("unlock");
}

#[test]
fn passphrase_opens_the_backup_only_if_allowed() {
    let (mut old, words) = backed_up();
    old.add("a", b"a");
    let key = PlatformKey::from_bytes([3; 32]);
    old.store.enroll_platform_key(&key).expect("enrol");
    let mut remote = Fake::default();
    old.back_up(&mut remote);
    let secret = RestoreSecret::Passphrase(PASS);
    assert_eq!(
        phone().restore(&mut remote, secret).unwrap_err(),
        CoreError::Decrypt
    );

    old.store.allow_backup_passphrase(PASS).expect("allow");
    assert!(old.status().pending);
    old.back_up(&mut remote);
    let mut new = phone();
    assert_eq!(
        new.restore(&mut remote, RestoreSecret::Passphrase(b"wrong"))
            .unwrap_err(),
        CoreError::Decrypt
    );
    assert_eq!(
        new.restore(&mut remote, RestoreSecret::Passphrase(b""))
            .unwrap_err(),
        CoreError::EmptyPassphrase
    );
    new.restore(&mut remote, secret).expect("restore");
    // The biometric key can't leave the phone.
    assert_eq!(new.store.has_platform_key(), Ok(false));
    // Knowing the old passphrase isn't enough to skip verifying it.
    assert_eq!(
        new.store.change_passphrase(b"x", KdfParams::TEST),
        Err(CoreError::NotVerified)
    );
    new.store.lock();
    new.store.unlock(PASS).expect("same passphrase");

    // Not allowed any more: the next backup leaves it out again.
    old.store.forbid_backup_passphrase().expect("forbid");
    old.back_up(&mut remote);
    assert_eq!(
        phone().restore(&mut remote, secret).unwrap_err(),
        CoreError::Decrypt
    );
    phone()
        .restore(&mut remote, RestoreSecret::Recovery(&words))
        .expect("the words always work");
}

#[test]
fn an_unchanged_backup_keeps_the_date_a_restore_shows() {
    let (mut p, words) = backed_up();
    p.add("a", b"a");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    let first = p.status();
    assert!(first.last_checked >= first.last_backup);

    // Times are in whole seconds.
    std::thread::sleep(std::time::Duration::from_millis(1100));
    p.back_up(&mut remote);
    let second = p.status();
    assert_eq!(second.last_backup, first.last_backup);
    assert!(second.last_checked > first.last_checked);
    let new = phone();
    fetch_heads(&new.root, &mut remote).expect("fetch");
    let shown = new
        .store
        .open_backup(RestoreSecret::Recovery(&words))
        .expect("open")
        .summary()
        .created_at;
    assert_eq!(second.last_backup, Some(shown));

    // A new backup has a new date.
    p.add("b", b"b");
    p.back_up(&mut remote);
    assert!(p.status().last_backup > first.last_backup);
}

#[test]
fn uploads_only_what_is_new_and_removes_what_is_gone() {
    let (mut p, words) = backed_up();
    let a = p.add("a", b"aaaa");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    assert_eq!(remote.uploads.len(), 2); // blob, head
    assert!(remote.uploads[1].contains("-h-"));
    assert!(!p.status().pending);
    assert_eq!(pending(&p.root), Ok(false));
    assert!(p.status().last_backup.is_some());
    let stored: u64 = remote.files.iter().map(|(f, _)| f.size).sum();
    assert_eq!(p.status().size, stored);

    // Nothing changed: nothing is sent, although the vault was opened.
    assert_eq!(p.back_up(&mut remote), DONE);
    assert_eq!(remote.uploads.len(), 2);

    // One more item: its blob and a new head, and the old head goes.
    p.add("b", b"bbbb");
    p.back_up(&mut remote);
    assert_eq!(remote.uploads.len(), 4);
    assert_eq!(remote.files.len(), 3);

    p.store.delete(a).expect("delete");
    p.back_up(&mut remote);
    assert_eq!(remote.files.len(), 2);
    let mut new = phone();
    new.restore(&mut remote, RestoreSecret::Recovery(&words))
        .expect("restore");
    assert_eq!(
        new.store.list(ListFilter::default()).expect("list").len(),
        1
    );

    // Progress ends at the total.
    let (done, total) = *remote.progress.last().expect("progress");
    assert_eq!(done, total);
}

#[test]
fn nothing_readable_is_stored() {
    let (mut p, _) = backed_up();
    p.add("holiday-photo.jpg", b"the plaintext content");
    p.store.create_album("Secret album").expect("album");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    for (file, data) in &remote.files {
        assert!(file
            .name
            .bytes()
            .all(|b| b.is_ascii_hexdigit() || b"-h".contains(&b)));
        for needle in ["holiday", "plaintext", "Secret", "album"] {
            assert!(!data.windows(needle.len()).any(|w| w == needle.as_bytes()));
        }
    }
}

#[test]
fn an_interrupted_backup_continues_and_keeps_the_previous_one() {
    let (mut p, words) = backed_up();
    p.add("first", b"first");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    for i in 0..5 {
        p.add("more", &[i; 100]);
    }
    p.store.lock();
    remote.fail_after = Some((3, RemoteError::Unavailable));
    assert_eq!(
        p.run(&mut remote),
        Err(CoreError::Remote(RemoteError::Unavailable))
    );
    remote.fail_after = None;

    // The old backup still restores.
    let mut other = phone();
    other
        .restore(&mut remote.clone(), RestoreSecret::Recovery(&words))
        .expect("restore");
    assert_eq!(
        other.store.list(ListFilter::default()).expect("list").len(),
        1
    );

    remote.uploads.clear();
    assert_eq!(p.run(&mut remote), Ok(DONE));
    assert_eq!(remote.uploads.len(), 3); // the other two blobs, and the head
    p.store.unlock(PASS).expect("unlock");
    assert_eq!(p.problem(), None);
}

#[test]
fn an_item_deleted_during_a_backup_never_leaves_a_broken_one() {
    let (mut p, _) = backed_up();
    p.add("a", b"aaaa");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    let before: Vec<String> = remote.names().iter().map(|n| (*n).to_owned()).collect();

    p.add("b", b"bbbb");
    p.store.lock();
    // What `delete` does first to a blob.
    remote.before_upload = Some(|path| fs::rename(path, path.with_extension("tmp")).expect("mv"));
    let report = p.run(&mut remote).expect("run");
    assert_eq!((report.completed, report.stale), (0, 1));
    // The previous head is still the only one.
    let heads: Vec<&str> = remote
        .names()
        .into_iter()
        .filter(|n| n.contains("-h-"))
        .collect();
    assert_eq!(heads.len(), 1);
    assert!(before.contains(&heads[0].to_owned()));
}

#[test]
fn failures_are_reported_to_the_user() {
    let (mut p, _) = backed_up();
    p.add("a", b"a");
    for (error, problem) in [
        (RemoteError::SignIn, Some(BackupProblem::SignIn)),
        (RemoteError::Full, Some(BackupProblem::StorageFull)),
        (RemoteError::Failed, Some(BackupProblem::Failed)),
        // Not a problem: it is tried again later. The last one stays.
        (RemoteError::Unavailable, Some(BackupProblem::Failed)),
        (RemoteError::Cancelled, Some(BackupProblem::Failed)),
    ] {
        let mut remote = Fake {
            fail_after: Some((0, error)),
            ..Fake::default()
        };
        assert_eq!(p.run(&mut remote), Err(CoreError::Remote(error)));
        assert_eq!(p.problem(), problem);
    }
    p.back_up(&mut Fake::default());
    assert_eq!(p.problem(), None);
}

#[test]
fn wifi_only_waits_on_a_metered_network() {
    let (mut p, _) = backed_up();
    p.add("a", b"a");
    p.store.prepare_backup().expect("prepare");
    assert_eq!(needs(&p.root), Ok(Needs::Wifi));
    let mut remote = Fake::default();
    assert_eq!(run(&p.root, true, &mut remote), Ok(RunReport::default()));
    assert!(remote.files.is_empty());

    p.store.enable_backup(false).expect("any network");
    assert_eq!(needs(&p.root), Ok(Needs::Network));
    assert_eq!(run(&p.root, true, &mut remote), Ok(DONE));
}

#[test]
fn turning_off_deletes_everything_of_this_vault_only() {
    let (mut p, _) = backed_up();
    p.add("a", b"a");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    let (mut q, _) = backed_up();
    q.back_up(&mut remote);
    let theirs = 1;

    p.store.disable_backup().expect("off");
    assert!(p.status().deleting);
    assert_eq!(pending(&p.root), Ok(true));
    remote.fail_after = Some((0, RemoteError::Unavailable));
    p.run(&mut remote).expect_err("offline");
    assert!(p.status().deleting, "tried again later");
    remote.fail_after = None;
    p.run(&mut remote).expect("run");
    assert_eq!(remote.files.len(), theirs);
    assert_eq!(p.store.backup_status(), Ok(None));
    assert_eq!(needs(&p.root), Ok(Needs::Nothing));
    assert!(!p.vault_dir().join("backup").exists());

    // Changes no longer leave anything behind, and it can be turned on again.
    p.add("b", b"b");
    p.store.lock();
    p.store.unlock(PASS).expect("unlock");
    assert_eq!(p.store.backup_status(), Ok(None));
    p.store.enable_backup(true).expect("on");
    assert_eq!(p.back_up(&mut remote), DONE);
}

#[test]
fn a_second_phone_stops_the_first_until_the_user_decides() {
    let (mut old, words) = backed_up();
    old.add("a", b"a");
    let mut remote = Fake::default();
    old.back_up(&mut remote);

    let mut new = phone();
    new.restore(&mut remote, RestoreSecret::Recovery(&words))
        .expect("restore");
    assert!(new.status().pending);
    new.add("only on the new phone", b"n");
    new.store.lock();
    assert_eq!(new.run(&mut remote), Ok(DONE));

    let before = remote.names().join(" ");
    old.add("only on the old phone", b"o");
    let report = old.back_up(&mut remote);
    assert_eq!((report.completed, report.blocked), (0, 1));
    assert_eq!(old.problem(), Some(BackupProblem::OtherPhone));
    assert_eq!(pending(&old.root), Ok(false));
    assert_eq!(remote.names().join(" "), before);

    // Turning it off here must not delete the new phone's backup.
    let mut elsewhere = remote.clone();
    old.store.take_over_backup().expect("take over");
    assert_eq!(old.back_up(&mut elsewhere), DONE);
    assert_eq!(old.problem(), None);
    new.run(&mut elsewhere).expect("run");
    new.store
        .unlock_with_recovery_phrase(&words)
        .expect("unlock");
    assert_eq!(new.problem(), Some(BackupProblem::OtherPhone));
    let kept = elsewhere.files.len();
    new.store.disable_backup().expect("off");
    new.run(&mut elsewhere).expect("run");
    assert_eq!(elsewhere.files.len(), kept);
    assert_eq!(new.store.backup_status(), Ok(None));
}

#[test]
fn a_rolled_back_or_deleted_backup_is_replaced() {
    let (mut p, words) = backed_up();
    p.add("a", b"a");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    let old = remote.clone();
    p.add("b", b"b");
    p.back_up(&mut remote);

    remote = old;
    p.back_up(&mut remote);
    assert_eq!(p.problem(), Some(BackupProblem::RolledBack));
    // Stays until the user has seen it.
    p.back_up(&mut remote);
    assert_eq!(p.problem(), Some(BackupProblem::RolledBack));
    p.store.dismiss_backup_warning().expect("dismiss");
    assert_eq!(p.problem(), None);
    let restored = |remote: &mut Fake| {
        let mut new = phone();
        new.restore(remote, RestoreSecret::Recovery(&words))
            .expect("restore");
        new.store.list(ListFilter::default()).expect("list").len()
    };
    assert_eq!(restored(&mut remote), 2);

    // Deleted by the user in Google's settings.
    let mut empty = Fake::default();
    assert_eq!(p.back_up(&mut empty), DONE);
    assert_eq!(p.problem(), None);
    assert_eq!(restored(&mut empty), 2);
}

#[test]
fn a_damaged_vault_never_replaces_a_good_backup() {
    let (mut p, words) = backed_up();
    p.add("a", b"a");
    p.add("b", b"b");
    let mut remote = Fake::default();
    p.back_up(&mut remote);
    let records = p.vault_dir().join("records");
    let id = p.store.list(ListFilter::default()).expect("list")[0].id;
    p.store.lock();
    fs::write(records.join(id.to_hex()), b"bit rot").expect("damage");
    p.store.unlock(PASS).expect("unlock");
    p.add("c", b"c");
    assert_eq!(p.store.prepare_backup(), Err(CoreError::BackupDamaged));
    p.back_up(&mut remote);
    assert_eq!(p.problem(), Some(BackupProblem::Damaged));

    let mut new = phone();
    new.restore(&mut remote, RestoreSecret::Recovery(&words))
        .expect("restore");
    assert!(new.store.get(id).is_ok());
}

#[test]
fn an_interrupted_restore_continues() {
    let (mut old, words) = backed_up();
    for i in 0..4 {
        old.add("x", &[i; 1000]);
    }
    let mut remote = Fake::default();
    old.back_up(&mut remote);

    let mut new = phone();
    fetch_heads(&new.root, &mut remote).expect("heads");
    let mut opened = new
        .store
        .open_backup(RestoreSecret::Recovery(&words))
        .expect("open");
    assert_eq!(opened.summary().items, 4);
    remote.fail_after = Some((2, RemoteError::Unavailable));
    opened.download(&mut remote).expect_err("offline");
    // It can't be finished half way.
    assert_eq!(
        new.store.finish_restore(opened, true, true).unwrap_err(),
        CoreError::InvalidInput
    );
    assert_eq!(new.store.vault_count(), Ok(0));

    remote.fail_after = None;
    remote.downloads = 0;
    new.restore(&mut remote, RestoreSecret::Recovery(&words))
        .expect("restore");
    assert_eq!(remote.downloads, 2);

    // Again on the same phone.
    assert_eq!(
        new.restore(&mut remote, RestoreSecret::Recovery(&words))
            .unwrap_err(),
        CoreError::AlreadyRestored
    );
}

#[test]
fn damaged_blobs_are_found_and_the_rest_can_be_restored() {
    let (mut old, words) = backed_up();
    for i in 0..4 {
        old.add("x", &[i; 1000]);
    }
    let mut good = Fake::default();
    old.back_up(&mut good);

    let damage: [fn(&mut Fake); 4] = [
        |r| r.blobs()[0].1[500] ^= 1,
        |r| {
            // Swapped: both are genuine, but not each other.
            let data = r.blobs()[0].1.clone();
            let other = std::mem::replace(&mut r.blobs()[1].1, data);
            r.blobs()[0].1 = other;
        },
        |r| {
            // Truncated, and its size with it.
            let blob = &mut r.blobs()[0];
            blob.1.truncate(900);
            blob.0.size = 900;
        },
        |r| {
            let id = r.blobs()[0].0.id.clone();
            r.delete(&id).expect("delete");
        },
    ];
    for (i, damage) in damage.into_iter().enumerate() {
        let mut remote = good.clone();
        damage(&mut remote);
        let broken = if i == 1 { 2 } else { 1 };
        let mut new = phone();
        fetch_heads(&new.root, &mut remote).expect("heads");
        let open = |new: &Phone, remote: &mut Fake| {
            let mut opened = new
                .store
                .open_backup(RestoreSecret::Recovery(&words))
                .expect("open");
            let report = opened.download(remote).expect("download");
            assert_eq!(report.damaged_items, broken);
            opened
        };
        let opened = open(&new, &mut remote);
        assert_eq!(
            new.store.finish_restore(opened, false, true).unwrap_err(),
            CoreError::Decrypt
        );
        let opened = open(&new, &mut remote);
        new.store
            .finish_restore(opened, true, true)
            .expect("without the damaged ones");
        let items = new.store.list(ListFilter::default()).expect("list");
        assert_eq!(items.len(), 4 - broken);
        for item in items {
            new.store.verify(item.id, std::io::sink()).expect("intact");
        }
        assert_eq!(new.store.skipped_records(), Ok(0));
    }
}

#[test]
fn a_document_with_a_damaged_page_keeps_the_rest() {
    let (mut old, words) = backed_up();
    let mut request = ImportRequest::new("lease", ItemType::Document, 1_700_000_000);
    request.pages = vec![vec![1; 100], vec![2; 40_000], vec![3; 100]];
    let id = old.store.import(&b"%PDF"[..], request).expect("import");
    old.store
        .set_page_text(id, 2, "signed".into(), None)
        .expect("text");
    let mut remote = Fake::default();
    old.back_up(&mut remote);
    assert_eq!(remote.blobs().len(), 4, "the PDF and three pages");

    // The second page is the only large blob.
    let blobs = remote.blobs();
    let page = blobs.into_iter().max_by_key(|(f, _)| f.size);
    page.expect("blob").1[500] ^= 1;

    let mut new = phone();
    fetch_heads(&new.root, &mut remote).expect("heads");
    let open = |new: &Phone, remote: &mut Fake| {
        let secret = RestoreSecret::Recovery(&words);
        let mut opened = new.store.open_backup(secret).expect("open");
        let report = opened.download(remote).expect("download");
        assert_eq!(report.damaged_items, 1, "the user is told");
        opened
    };
    let opened = open(&new, &mut remote);
    let refused = new.store.finish_restore(opened, false, true);
    assert_eq!(refused, Err(CoreError::Decrypt));
    let opened = open(&new, &mut remote);
    let restored = new.store.finish_restore(opened, true, true);
    restored.expect("without the damaged page");

    assert_eq!(new.read(id), b"%PDF");
    assert_eq!(new.store.get(id).expect("get").pages.len(), 2);
    assert_eq!(*new.store.read_page(id, 0).expect("page"), vec![1; 100]);
    assert_eq!(*new.store.read_page(id, 1).expect("page"), vec![3; 100]);
    assert_eq!(new.store.search("signed").expect("search").len(), 1);
}

#[test]
fn a_tampered_head_is_refused() {
    let (mut old, words) = backed_up();
    old.add("a", b"a");
    old.store.allow_backup_passphrase(PASS).expect("allow");
    let mut good = Fake::default();
    old.back_up(&mut good);
    let open = |remote: &mut Fake, secret: RestoreSecret<'_>| {
        let new = phone();
        fetch_heads(&new.root, remote)?;
        new.store.open_backup(secret).map(|_| ())
    };
    assert_eq!(open(&mut good, RestoreSecret::Recovery(&words)), Ok(()));

    // Every byte matters whichever secret is used, including the slot of
    // the other one: the manifest authenticates them all.
    let len = good.head().1.len();
    for at in (0..258).step_by(7).chain(258..300).chain([len - 1]) {
        let mut remote = good.clone();
        remote.head().1[at] ^= 1;
        let secret = RestoreSecret::Recovery(&words);
        assert!(open(&mut remote, secret).is_err(), "byte {at}");
    }
    for len in [0, 4, 36, 257, 258, 300, len - 1] {
        let mut remote = good.clone();
        let head = remote.head();
        head.1.truncate(len);
        head.0.size = len as u64;
        assert!(open(&mut remote, RestoreSecret::Recovery(&words)).is_err());
    }

    // An old head can't be passed off as a newer one.
    let mut remote = good.clone();
    let head = remote.head();
    let mut name = HeadName::parse(&head.0.name).expect("name");
    name.generation += 5;
    head.0.name = name.to_name();
    assert_eq!(
        open(&mut remote, RestoreSecret::Recovery(&words)),
        Err(CoreError::Decrypt)
    );
}

#[test]
fn finds_the_right_vault_among_several() {
    let mut remote = Fake::default();
    let (mut a, words_a) = backed_up();
    let item = a.add("a", b"in a");
    a.back_up(&mut remote);
    let (mut b, words_b) = backed_up();
    b.add("b", b"in b");
    b.back_up(&mut remote);

    let mut new = phone();
    let restored = new
        .restore(&mut remote, RestoreSecret::Recovery(&words_a))
        .expect("restore a");
    assert_eq!(Some(restored), a.store.current_vault());
    assert_eq!(new.read(item), b"in a");
    // The second one too, next to the first.
    new.restore(&mut remote, RestoreSecret::Recovery(&words_b))
        .expect("restore b");
    assert_eq!(new.store.vault_count(), Ok(2));

    let nobody = RecoveryPhrase::generate().expect("phrase");
    assert_eq!(
        phone()
            .restore(&mut remote, RestoreSecret::Recovery(&nobody))
            .unwrap_err(),
        CoreError::Decrypt
    );
    assert_eq!(
        fetch_heads(&phone().root, &mut Fake::default()),
        Err(CoreError::BackupNotFound)
    );
}

#[test]
fn needs_an_open_vault() {
    let mut p = phone();
    assert_eq!(p.store.enable_backup(true), Err(CoreError::Locked));
    assert_eq!(p.store.disable_backup(), Err(CoreError::Locked));
    assert_eq!(p.store.backup_status(), Err(CoreError::Locked));
    assert_eq!(p.store.prepare_backup(), Err(CoreError::Locked));
    assert_eq!(
        p.store.allow_backup_passphrase(PASS),
        Err(CoreError::Locked)
    );
    assert_eq!(p.store.take_over_backup(), Err(CoreError::Locked));
    assert_eq!(needs(&p.root), Ok(Needs::Nothing));
}

#[test]
fn a_change_is_remembered_across_a_crash() {
    let (mut p, _) = backed_up();
    p.back_up(&mut Fake::default());
    p.add("a", b"a");
    let dir = p.vault_dir();
    // Not locked: the app was killed.
    let mut store = VaultStore::open(&p.root).expect("open");
    assert!(BackupDir::of(&dir).is_changed());
    store.unlock(PASS).expect("unlock");
    store.lock();
    assert!(!BackupDir::of(&dir).is_changed());
}

#[test]
fn head_names() {
    let (p, _) = backed_up();
    let vault = p.store.current_vault().expect("vault");
    let name = HeadName::new(vault, 0x1f);
    assert_eq!(HeadName::parse(&name.to_name()), Some(name));
    for bad in ["", "x", "a-h-1-2", &name.to_name().to_uppercase()] {
        assert_eq!(HeadName::parse(bad), None);
    }
    assert_eq!(HeadName::parse(&(name.to_name() + "0")), None);
    assert!(HeadName::new(vault, 2) > HeadName::new(vault, 1));
}

#[test]
fn only_one_run_at_a_time() {
    struct Nested(PathBuf);
    impl Remote for Nested {
        fn list(&mut self) -> std::result::Result<Vec<RemoteFile>, RemoteError> {
            let second = run(&self.0, false, &mut Fake::default());
            assert_eq!(second, Err(CoreError::BackupBusy));
            Err(RemoteError::Unavailable)
        }
        fn upload(&mut self, _: &str, _: &Path) -> std::result::Result<(), RemoteError> {
            Ok(())
        }
        fn download(&mut self, _: &str, _: &Path, _: u64) -> std::result::Result<(), RemoteError> {
            Ok(())
        }
        fn delete(&mut self, _: &str) -> std::result::Result<(), RemoteError> {
            Ok(())
        }
    }
    let (p, _) = backed_up();
    run(&p.root, false, &mut Nested(p.root.clone())).expect_err("offline");
    p.run(&mut Fake::default()).expect("free again");
}

#[test]
fn a_new_recovery_phrase_opens_the_backup_from_the_next_run_on() {
    let (mut old, words) = backed_up();
    old.add("a", b"a");
    let mut remote = Fake::default();
    assert_eq!(old.back_up(&mut remote), DONE);
    let opens = |remote: &mut Fake, words: &RecoveryPhrase| {
        phone()
            .restore(remote, RestoreSecret::Recovery(words))
            .map(|_| ())
    };

    old.store.unlock(PASS).expect("unlock");
    old.store.verify_passphrase(PASS).expect("verify");
    let new = old.store.renew_recovery_phrase().expect("renew");
    old.store.confirm_recovery_phrase().expect("confirm");
    // Until it is replaced, the stored backup needs the old words.
    assert_eq!(opens(&mut remote, &words), Ok(()));
    assert_eq!(opens(&mut remote, &new), Err(CoreError::Decrypt));

    // Nothing else changed, but that is enough for another run.
    assert_eq!(old.back_up(&mut remote), DONE);
    assert_eq!(opens(&mut remote, &new), Ok(()));
    assert_eq!(opens(&mut remote, &words), Err(CoreError::Decrypt));
}

/// A phone with secure hardware, whose vaults need it.
fn phone_with_key() -> (Phone, Arc<FakeDevice>) {
    let mut p = phone();
    let device = Arc::new(FakeDevice::new());
    p.store.set_device_key(device.clone());
    (p, device)
}

#[test]
fn a_backup_opens_with_the_passphrase_on_another_phone() {
    let (mut old, _device) = phone_with_key();
    old.store
        .create_vault(PASS, KdfParams::TEST)
        .expect("create");
    old.store.unlock(PASS).expect("unlock");
    old.store.enable_backup(true).expect("enable");
    let a = old.add("a", b"a");
    let secret = RestoreSecret::Passphrase(PASS);
    let mut remote = Fake::default();
    old.back_up(&mut remote);
    let refused = phone_with_key().0.restore(&mut remote, secret);
    assert_eq!(refused.map(|_| ()), Err(CoreError::Decrypt));

    let sizes = |p: &Phone| {
        let vaults = fs::read_dir(p.root.join("vaults")).expect("vaults");
        let vault = vaults.map(|v| v.expect("vault").path()).next();
        let records = fs::read_dir(vault.expect("one").join("records")).expect("records");
        let mut sizes: Vec<u64> = records
            .map(|r| r.expect("record").metadata().expect("size").len())
            .collect();
        sizes.sort_unstable();
        sizes
    };
    let before = sizes(&old);

    // Allowing it needs the passphrase.
    assert_eq!(
        old.store.allow_backup_passphrase(b"wrong"),
        Err(CoreError::Decrypt)
    );
    old.store.allow_backup_passphrase(PASS).expect("allow");
    assert_eq!(sizes(&old), before, "the settings' size doesn't show it");
    old.back_up(&mut remote);
    let (mut new, _key) = phone_with_key();
    new.restore(&mut remote, secret).expect("restore");
    assert_eq!(new.read(a), b"a");
    // The next unlock ties it to the new phone.
    new.store.lock();
    new.store.unlock(PASS).expect("unlock");
    new.store.lock();
    new.store.unlock(PASS).expect("unlock with the new key");

    // A changed passphrase opens the next backup, and the old one doesn't.
    old.store.verify_passphrase(PASS).expect("verify");
    old.store
        .change_passphrase(b"another one", KdfParams::TEST)
        .expect("change");
    old.store.lock();
    old.run(&mut remote).expect("run");
    let refused = phone().restore(&mut remote, secret);
    assert_eq!(refused.map(|_| ()), Err(CoreError::Decrypt));
    phone()
        .restore(&mut remote, RestoreSecret::Passphrase(b"another one"))
        .expect("restore");
}

#[test]
fn a_backup_from_before_the_device_key_still_opens_after_the_change() {
    let (mut old, _words) = backed_up();
    old.add("a", b"a");
    // As the settings were then: allowed, and no slot of its own.
    old.store.allow_backup_passphrase(PASS).expect("allow");
    old.store.forget_backup_slot();
    let mut remote = Fake::default();
    old.store.set_device_key(Arc::new(FakeDevice::new()));
    old.back_up(&mut remote); // unlocks with the passphrase, so changes over
    old.add("b", b"b");
    old.back_up(&mut remote);
    phone()
        .restore(&mut remote, RestoreSecret::Passphrase(PASS))
        .expect("restore");
}
