//! The vault store as seen from Kotlin.
//!
//! Two things go straight between Kotlin and Rust over JNI
//! (`crate::android`), never through Dart: the platform key that the
//! Keystore releases for biometric unlock, and the bytes of media being
//! imported, exported or played. The store itself is an opaque handle owned
//! by Dart, so [`VaultApi::open`](crate::api::vault::VaultApi::open)
//! registers a weak reference here. When Dart drops the handle, Kotlin
//! simply finds no store.

#![cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android

use std::io::{Read, Write};
use std::sync::{Arc, Mutex, PoisonError, Weak};

use vault_core::store::ImportRequest;
use vault_core::{PlatformKey, VaultStore};

use crate::api::vault::{parse_item, VaultError};
use crate::shared::SharedStore;

static ACTIVE: Mutex<Weak<SharedStore>> = Mutex::new(Weak::new());

/// Makes `store` the one Kotlin uses.
pub(crate) fn register(store: &Arc<SharedStore>) {
    *ACTIVE.lock().unwrap_or_else(PoisonError::into_inner) = Arc::downgrade(store);
}

fn active() -> Result<Arc<SharedStore>, VaultError> {
    ACTIVE
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .upgrade()
        .ok_or(VaultError::Internal)
}

fn with_store<T>(
    f: impl FnOnce(&mut VaultStore) -> vault_core::Result<T>,
) -> Result<T, VaultError> {
    Ok(f(&mut *active()?.write()?)?)
}

/// Encrypts `input` into the open vault as a new item and returns its id.
pub(crate) fn import(input: impl Read, request: ImportRequest) -> Result<String, VaultError> {
    Ok(active()?.import(input, request)?.to_hex())
}

/// Decrypts an item to `output`. On error, discard what was written.
pub(crate) fn export(id: &str, output: impl Write) -> Result<(), VaultError> {
    active()?.read_to(parse_item(id)?, output)
}

/// Reads part of an item, for the video player. Returns the bytes copied;
/// fewer than `buf.len()` only at the end.
pub(crate) fn read_at(id: &str, offset: u64, buf: &mut [u8]) -> Result<usize, VaultError> {
    Ok(active()?.read()?.read_at(parse_item(id)?, offset, buf)?)
}

/// Unlocks whichever vault has this platform key. The caller zeroizes its
/// copy of the key bytes; `key` zeroizes itself.
pub(crate) fn unlock_with_platform_key(key: &PlatformKey) -> Result<(), VaultError> {
    with_store(|s| s.unlock_with_platform_key(key).map(|_| ()))
}

/// Enrols this platform key for the unlocked vault.
pub(crate) fn enroll_platform_key(key: &PlatformKey) -> Result<(), VaultError> {
    with_store(|s| s.enroll_platform_key(key))
}

#[cfg(test)]
mod tests {
    use vault_core::store::ItemType;

    use super::*;
    use crate::api::vault::VaultApi;

    // ACTIVE is process-global, so the whole flow is one test.
    #[test]
    fn kotlin_reaches_the_store_dart_opened() {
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

        // Media goes the same way.
        let request = || ImportRequest::new("a.mp4", ItemType::Video, 0);
        let item = import(&b"video bytes"[..], request()).expect("import");
        api.verify(item.clone()).expect("verify");
        let mut buf = [0u8; 5];
        assert_eq!(read_at(&item, 6, &mut buf), Ok(5));
        assert_eq!(&buf, b"bytes");
        let mut out = Vec::new();
        export(&item, &mut out).expect("export");
        assert_eq!(out, b"video bytes");
        assert_eq!(
            read_at("nonsense", 0, &mut buf),
            Err(VaultError::InvalidInput)
        );

        api.remove_platform_key().expect("remove");
        api.lock().expect("lock");
        assert_eq!(
            unlock_with_platform_key(&key),
            Err(VaultError::WrongSecretOrCorrupted)
        );

        assert_eq!(read_at(&item, 0, &mut buf), Err(VaultError::Locked));
        assert_eq!(export(&item, &mut Vec::new()), Err(VaultError::Locked));
        assert_eq!(import(&b"x"[..], request()), Err(VaultError::Locked));

        // Once Dart drops the handle, biometric unlock finds no store.
        drop(api);
        assert_eq!(unlock_with_platform_key(&key), Err(VaultError::Internal));
    }
}
