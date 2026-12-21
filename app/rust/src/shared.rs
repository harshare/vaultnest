//! The vault store as shared by Dart's handle and the Kotlin entry points.
//!
//! Importing or exporting a long video takes minutes, but locking must not
//! wait for it (threat model R5). So those run under the read lock, through
//! [`SharedStore::interruptible`], which makes their next read or write fail
//! once a lock is asked for.

use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicUsize, Ordering};
use std::sync::{RwLock, RwLockReadGuard, RwLockWriteGuard};

use vault_core::store::{ImportRequest, ItemId};
use vault_core::VaultStore;

use crate::api::vault::VaultError;

pub(crate) struct SharedStore {
    store: RwLock<VaultStore>,
    /// Lock requests waiting for running operations to stop.
    locking: AtomicUsize,
}

impl SharedStore {
    pub(crate) fn new(store: VaultStore) -> Self {
        Self {
            store: RwLock::new(store),
            locking: AtomicUsize::new(0),
        }
    }

    pub(crate) fn read(&self) -> Result<RwLockReadGuard<'_, VaultStore>, VaultError> {
        self.store.read().map_err(|_| VaultError::Internal)
    }

    pub(crate) fn write(&self) -> Result<RwLockWriteGuard<'_, VaultStore>, VaultError> {
        self.store.write().map_err(|_| VaultError::Internal)
    }

    /// Stops running imports, exports and reads, then locks.
    pub(crate) fn lock(&self) -> Result<(), VaultError> {
        self.locking.fetch_add(1, Ordering::SeqCst);
        let result = self.write().map(|mut store| store.lock());
        self.locking.fetch_sub(1, Ordering::SeqCst);
        result
    }

    /// Encrypts `input` into the vault and returns the new item's id. The
    /// vault stays readable meanwhile.
    pub(crate) fn import(
        &self,
        input: impl Read,
        request: ImportRequest,
    ) -> Result<ItemId, VaultError> {
        let prepared = self
            .read()?
            .prepare_import(self.interruptible(input), request)
            .map_err(|e| self.reason(e))?;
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
        self.inner.flush()
    }
}

#[cfg(test)]
mod tests {
    use std::sync::mpsc;
    use std::sync::Arc;
    use std::time::Duration;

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
                shared.import(Endless(Some(started)), request)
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

        shared.lock().expect("lock");
        assert_eq!(importing.join().expect("join"), Err(VaultError::Locked));
        assert!(!shared.read().expect("read").is_unlocked());
        let blobs = dir.path().join("vaults").join(vault.to_hex()).join("blobs");
        assert_eq!(std::fs::read_dir(blobs).expect("blobs").count(), 0);
    }
}
