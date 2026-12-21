//! The vault store as seen by biometric unlock.
//!
//! On Android the Keystore releases the platform key to Kotlin, which hands
//! it to Rust over JNI (`crate::android`). The store itself is an opaque
//! handle owned by Dart, so [`VaultApi::open`](crate::api::vault::VaultApi::open)
//! registers a weak reference here. When Dart drops the handle, biometric
//! unlock simply finds no store.

use std::sync::{Arc, Mutex, PoisonError, RwLock, Weak};

use vault_core::{PlatformKey, VaultStore};

use crate::api::vault::VaultError;

static ACTIVE: Mutex<Weak<RwLock<VaultStore>>> = Mutex::new(Weak::new());

/// Makes `store` the one biometric unlock uses.
pub(crate) fn register(store: &Arc<RwLock<VaultStore>>) {
    *ACTIVE.lock().unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(store);
}

fn with_store<T>(
    f: impl FnOnce(&mut VaultStore) -> vault_core::Result<T>,
) -> Result<T, VaultError> {
    let store = ACTIVE
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .upgrade()
        .ok_or(VaultError::Internal)?;
    let mut store = store.write().map_err(|_| VaultError::Internal)?;
    Ok(f(&mut store)?)
}

/// Unlocks whichever vault has this platform key. The caller zeroizes its
/// copy of the key bytes; `key` zeroizes itself.
#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android
pub(crate) fn unlock_with_platform_key(key: &PlatformKey) -> Result<(), VaultError> {
    with_store(|s| s.unlock_with_platform_key(key).map(|_| ()))
}

/// Enrols this platform key for the unlocked vault.
#[cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android
pub(crate) fn enroll_platform_key(key: &PlatformKey) -> Result<(), VaultError> {
    with_store(|s| s.enroll_platform_key(key))
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::api::vault::VaultApi;

    // ACTIVE is process-global, so the whole flow is one test.
    #[test]
    fn biometric_path_reaches_the_store_dart_opened() {
        let key = PlatformKey::from_bytes([7; 32]);
        let wrong = PlatformKey::from_bytes([8; 32]);

        let dir = tempfile::tempdir().expect("tempdir");
        let root = dir.path().to_str().expect("utf-8").to_owned();
        let api = VaultApi::open(root).expect("open");
        api.create_vault(b"correct horse".to_vec()).expect("create");

        // Locked: enrolment needs an unlocked vault.
        assert_eq!(enroll_platform_key(&key), Err(VaultError::Locked));
        assert_eq!(api.has_platform_key(), Err(VaultError::Locked));
        assert_eq!(api.current_vault_id(), None);

        let id = api.unlock(b"correct horse".to_vec()).expect("unlock");
        assert_eq!(api.has_platform_key(), Ok(false));
        enroll_platform_key(&key).expect("enrol");
        assert_eq!(api.has_platform_key(), Ok(true));

        api.lock().expect("lock");
        assert_eq!(
            unlock_with_platform_key(&wrong),
            Err(VaultError::WrongSecretOrCorrupted)
        );
        assert!(!api.is_unlocked());
        unlock_with_platform_key(&key).expect("biometric unlock");
        assert!(api.is_unlocked());
        assert_eq!(api.current_vault_id(), Some(id));

        api.remove_platform_key().expect("remove");
        api.lock().expect("lock");
        assert_eq!(
            unlock_with_platform_key(&key),
            Err(VaultError::WrongSecretOrCorrupted)
        );

        // Once Dart drops the handle, biometric unlock finds no store.
        drop(api);
        assert_eq!(unlock_with_platform_key(&key), Err(VaultError::Internal));
    }
}
