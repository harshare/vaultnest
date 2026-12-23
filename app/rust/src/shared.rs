//! The vault store as shared by Dart's handle and the Kotlin entry points.
//!
//! Importing or exporting a long video takes minutes, but locking must not
//! wait for it (threat model R5). So those run under the read lock, through
//! [`SharedStore::interruptible`], which makes their next read or write fail
//! once a lock is asked for.

use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{Mutex, PoisonError, RwLock, RwLockReadGuard, RwLockWriteGuard};

use vault_core::backup::OpenedBackup;
use vault_core::store::{ImportRequest, ItemId};
use vault_core::VaultStore;

use crate::api::vault::VaultError;
use crate::documents::{Documents, Session};

pub(crate) struct SharedStore {
    store: RwLock<VaultStore>,
    /// Lock requests waiting for running operations to stop.
    locking: AtomicUsize,
    /// The backup being restored. It holds that vault's key.
    restoring: Mutex<Restoring>,
    pub(crate) documents: Documents,
}

#[derive(Default)]
struct Restoring {
    /// Taken out while it downloads.
    opened: Option<OpenedBackup>,
    /// Counts cancellations, so a download that was cancelled doesn't put its
    /// backup back.
    epoch: usize,
}

impl SharedStore {
    pub(crate) fn new(store: VaultStore) -> Self {
        Self {
            store: RwLock::new(store),
            locking: AtomicUsize::new(0),
            restoring: Mutex::default(),
            documents: Documents::default(),
        }
    }

    pub(crate) fn read(&self) -> Result<RwLockReadGuard<'_, VaultStore>, VaultError> {
        self.store.read().map_err(|_| VaultError::Internal)
    }

    pub(crate) fn write(&self) -> Result<RwLockWriteGuard<'_, VaultStore>, VaultError> {
        self.store.write().map_err(|_| VaultError::Internal)
    }

    /// Stops running imports, exports and reads, then locks.
    pub(crate) fn lock(&self) {
        self.locking.fetch_add(1, Ordering::SeqCst);
        // Also after a panic elsewhere: the keys must go in any case.
        let mut store = self.store.write().unwrap_or_else(PoisonError::into_inner);
        // While nobody else can get the store.
        self.documents.lock();
        store.lock();
        // Nothing of the vault is left that the panic could have broken.
        self.store.clear_poison();
        self.locking.fetch_sub(1, Ordering::SeqCst);
    }

    /// Keeps an opened backup for the next steps of a restore.
    pub(crate) fn start_restore(&self, opened: OpenedBackup) {
        self.restoring().opened = Some(opened);
    }

    /// Runs `step` on it, without holding up [`SharedStore::cancel_restore`].
    pub(crate) fn with_restore<T>(
        &self,
        step: impl FnOnce(&mut OpenedBackup) -> vault_core::Result<T>,
    ) -> Result<T, VaultError> {
        let (mut opened, epoch) = {
            let mut restoring = self.restoring();
            let opened = restoring.opened.take().ok_or(VaultError::Locked)?;
            (opened, restoring.epoch)
        };
        let result = step(&mut opened);
        let mut restoring = self.restoring();
        if restoring.epoch != epoch {
            return Err(VaultError::Locked);
        }
        restoring.opened = Some(opened);
        Ok(result?)
    }

    /// Takes it for the last step.
    pub(crate) fn take_restore(&self) -> Result<OpenedBackup, VaultError> {
        self.restoring().opened.take().ok_or(VaultError::Locked)
    }

    /// Drops it and its key: at once, or as soon as a running step notices
    /// that it was stopped. What was downloaded stays, as ciphertext.
    pub(crate) fn cancel_restore(&self) {
        let mut restoring = self.restoring();
        restoring.epoch += 1;
        restoring.opened = None;
    }

    fn restoring(&self) -> std::sync::MutexGuard<'_, Restoring> {
        self.restoring
            .lock()
            .unwrap_or_else(PoisonError::into_inner)
    }

    /// Encrypts `input` into the vault and returns the new item's id. The
    /// vault stays readable meanwhile. Fails if `session` has ended, so that
    /// nothing ends in a vault opened later.
    pub(crate) fn import(
        &self,
        session: Session,
        input: impl Read,
        request: ImportRequest,
    ) -> Result<ItemId, VaultError> {
        let store = self.read()?;
        // A session can't end while the store is borrowed.
        self.documents.check(session)?;
        let prepared = store
            .prepare_import(self.interruptible(input), request)
            .map_err(|e| self.reason(e))?;
        drop(store);
        Ok(self.write()?.commit_import(prepared)?)
    }

    /// Decrypts an item to `output`. On error, discard what was written.
    pub(crate) fn read_to(&self, id: ItemId, output: impl Write) -> Result<(), VaultError> {
        self.read()?
            .read_stream(id, self.interruptible(output))
            .map(|_| ())
            .map_err(|e| self.reason(e))
    }

    /// Checks that an item reads back in full.
    pub(crate) fn verify(&self, id: ItemId) -> Result<(), VaultError> {
        self.read()?
            .verify(id, self.interruptible(io::sink()))
            .map_err(|e| self.reason(e))
    }

    fn interruptible<T>(&self, inner: T) -> Interruptible<'_, T> {
        Interruptible {
            inner,
            locking: &self.locking,
        }
    }

    /// An operation cut short by a lock reports that, not an I/O error.
    fn reason(&self, error: vault_core::CoreError) -> VaultError {
        if self.locking.load(Ordering::SeqCst) > 0 {
            VaultError::Locked
        } else {
            error.into()
        }
    }
}

struct Interruptible<'a, T> {
    inner: T,
    locking: &'a AtomicUsize,
}

impl<T> Interruptible<'_, T> {
    fn check(&self) -> io::Result<()> {
        if self.locking.load(Ordering::SeqCst) > 0 {
            // Not `Interrupted`, which callers retry.
            return Err(io::ErrorKind::ConnectionAborted.into());
        }
        Ok(())
    }
}

impl<R: Read> Read for Interruptible<'_, R> {
    fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
        self.check()?;
        self.inner.read(buf)
    }
}

impl<W: Write> Write for Interruptible<'_, W> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        self.check()?;
        self.inner.write(buf)
    }

    fn flush(&mut self) -> io::Result<()> {
        self.check()?;
        self.inner.flush()
    }
}

#[cfg(test)]
mod tests {
    use std::path::{Path, PathBuf};
    use std::sync::mpsc;
    use std::sync::Arc;
    use std::time::Duration;

    use vault_core::backup::{self, Remote, RemoteError, RemoteFile, RestoreSecret};
    use vault_core::store::{ItemType, ListFilter};
    use vault_core::KdfParams;

    use super::*;

    /// Never ends, and says when it is first read.
    struct Endless(Option<mpsc::Sender<()>>);

    impl Read for Endless {
        fn read(&mut self, buf: &mut [u8]) -> io::Result<usize> {
            if let Some(started) = self.0.take() {
                started.send(()).expect("test is listening");
            }
            std::thread::sleep(Duration::from_millis(1));
            buf.fill(7);
            Ok(buf.len())
        }
    }

    #[test]
    fn locking_stops_a_running_import_and_keeps_nothing_of_it() {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut store = VaultStore::open(dir.path()).expect("open");
        let vault = store
            .create_vault(b"correct horse", KdfParams::MOBILE)
            .expect("create")
            .vault_id;
        store.unlock(b"correct horse").expect("unlock");
        let shared = Arc::new(SharedStore::new(store));

        let (started, wait) = mpsc::channel();
        let importing = std::thread::spawn({
            let shared = Arc::clone(&shared);
            move || {
                let request = ImportRequest::new("clip.mp4", ItemType::Video, 0);
                shared.import(shared.session()?, Endless(Some(started)), request)
            }
        });
        wait.recv().expect("import started");
        // The vault is readable while importing.
        assert!(shared
            .read()
            .expect("read")
            .list(ListFilter::default())
            .expect("list")
            .is_empty());

        shared.lock();
        assert_eq!(importing.join().expect("join"), Err(VaultError::Locked));
        assert!(!shared.read().expect("read").is_unlocked());
        let blobs = dir.path().join("vaults").join(vault.to_hex()).join("blobs");
        assert_eq!(std::fs::read_dir(blobs).expect("blobs").count(), 0);
    }

    fn two_vaults() -> (tempfile::TempDir, Arc<SharedStore>) {
        let dir = tempfile::tempdir().expect("tempdir");
        let mut store = VaultStore::open(dir.path()).expect("open");
        for passphrase in [&b"correct horse"[..], b"another horse"] {
            store
                .create_vault(passphrase, KdfParams::MOBILE)
                .expect("create");
        }
        store.unlock(b"correct horse").expect("unlock");
        (dir, Arc::new(SharedStore::new(store)))
    }

    #[test]
    fn an_import_never_ends_in_a_vault_opened_later() {
        let (_dir, shared) = two_vaults();
        let request = || ImportRequest::new("a.jpg", ItemType::Photo, 0);
        let session = shared.session().expect("session");
        shared
            .import(session, &b"photo"[..], request())
            .expect("import");

        shared.lock();
        let unlock = |passphrase| shared.write().expect("write").unlock(passphrase);
        unlock(b"another horse").expect("unlock");
        assert_eq!(
            shared.import(session, &b"photo"[..], request()),
            Err(VaultError::Locked)
        );
        let items = shared.read().expect("read").list(ListFilter::default());
        assert!(items.expect("list").is_empty());
    }

    #[test]
    fn locking_works_after_a_panic() {
        let (_dir, shared) = two_vaults();
        let panicking = std::thread::spawn({
            let shared = Arc::clone(&shared);
            move || {
                let _store = shared.write();
                panic!("for this test");
            }
        });
        assert!(panicking.join().is_err());
        assert!(shared.read().is_err());

        shared.lock();
        let mut store = shared.write().expect("usable again");
        assert!(!store.is_unlocked());
        store.unlock(b"correct horse").expect("unlock");
    }

    #[test]
    fn a_cancelled_restore_drops_the_key_even_while_downloading() {
        let phone = tempfile::tempdir().expect("tempdir");
        let cloud = tempfile::tempdir().expect("tempdir");
        let mut remote = Folder(cloud.path().to_owned());
        let mut old = VaultStore::open(phone.path()).expect("open");
        let created = old.create_vault(b"correct horse", KdfParams::MOBILE);
        let words = created.expect("create").recovery_phrase;
        old.unlock(b"correct horse").expect("unlock");
        old.enable_backup(true).expect("on");
        backup::run(phone.path(), false, &mut remote).expect("back up");

        let dir = tempfile::tempdir().expect("tempdir");
        backup::fetch_heads(dir.path(), &mut remote).expect("fetch");
        let shared = SharedStore::new(VaultStore::open(dir.path()).expect("open"));
        let open = || {
            let store = shared.read().expect("read");
            store.open_backup(RestoreSecret::Recovery(&words))
        };

        shared.start_restore(open().expect("open"));
        let result = shared.with_restore(|opened| {
            shared.cancel_restore();
            opened.download(&mut remote)
        });
        assert_eq!(result, Err(VaultError::Locked));
        assert!(shared.take_restore().is_err());

        shared.start_restore(open().expect("open"));
        shared
            .with_restore(|opened| opened.download(&mut remote))
            .expect("download");
        let opened = shared.take_restore().expect("still there");
        let mut store = shared.write().expect("write");
        store.finish_restore(opened, false, true).expect("finish");
        assert!(store.is_unlocked());
    }

    /// Backup storage in a directory.
    struct Folder(PathBuf);

    impl Remote for Folder {
        fn list(&mut self) -> Result<Vec<RemoteFile>, RemoteError> {
            let entries = std::fs::read_dir(&self.0).map_err(|_| RemoteError::Failed)?;
            Ok(entries
                .map(|e| {
                    let e = e.expect("entry");
                    let name = e.file_name().into_string().expect("name");
                    RemoteFile {
                        id: name.clone(),
                        name,
                        size: e.metadata().expect("metadata").len(),
                    }
                })
                .collect())
        }
        fn upload(&mut self, name: &str, path: &Path) -> Result<(), RemoteError> {
            std::fs::copy(path, self.0.join(name)).expect("copy");
            Ok(())
        }
        fn download(&mut self, id: &str, path: &Path, _: u64) -> Result<(), RemoteError> {
            std::fs::copy(self.0.join(id), path).expect("copy");
            Ok(())
        }
        fn delete(&mut self, id: &str) -> Result<(), RemoteError> {
            std::fs::remove_file(self.0.join(id)).expect("remove");
            Ok(())
        }
    }
}
