//! The process-wide vault store. Lives here, outside `api`, so that Dart
//! (through `api::vault`) and native code (for example a JNI entry point that
//! receives a platform key from the Android Keystore) share one store and one
//! unlocked session, and key material never has to pass through Dart.

use std::path::PathBuf;
use std::sync::{Mutex, MutexGuard, PoisonError};

use vault_core::{CoreError, VaultStore};

use crate::api::vault::VaultError;

static STORE: Mutex<Option<VaultStore>> = Mutex::new(None);

fn guard() -> MutexGuard<'static, Option<VaultStore>> {
    // A panic while the lock was held cannot leave a half-written key: the
    // store's own state changes are all-or-nothing. Keep going.
    STORE.lock().unwrap_or_else(PoisonError::into_inner)
}

/// Opens the store under `root`, replacing (and so locking) any open one.
pub(crate) fn open(root: PathBuf) -> Result<(), VaultError> {
    let store = VaultStore::open(root)?;
    *guard() = Some(store);
    Ok(())
}

/// Runs `f` on the open store. Fails with [`VaultError::NotOpen`] before
/// [`open`].
pub(crate) fn with_store<R>(
    f: impl FnOnce(&mut VaultStore) -> Result<R, CoreError>,
) -> Result<R, VaultError> {
    let mut store = guard();
    let store = store.as_mut().ok_or(VaultError::NotOpen)?;
    Ok(f(store)?)
}

/// Locks the open vault, if any. Never fails.
pub(crate) fn lock() {
    if let Some(store) = guard().as_mut() {
        store.lock();
    }
}

/// Whether a vault is open and unlocked.
pub(crate) fn is_unlocked() -> bool {
    guard().as_ref().is_some_and(VaultStore::is_unlocked)
}
