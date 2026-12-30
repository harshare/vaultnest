//! The vault store as seen from Kotlin.
//!
//! Three things go straight between Kotlin and Rust over JNI
//! (`crate::android`), never through Dart: the platform key that the
//! Keystore releases for biometric unlock, what the Keystore's own key makes
//! of a passphrase, and the bytes of media being imported, exported, played or
//! captured by the in-vault camera. The store itself is an opaque handle owned
//! by Dart, so [`VaultApi::open`](crate::api::vault::VaultApi::open)
//! registers a weak reference here. When Dart drops the handle, Kotlin
//! simply finds no store.

#![cfg_attr(not(target_os = "android"), allow(dead_code))] // used by crate::android and crate::ios

use std::io::{Read, Write};
use std::path::Path;
use std::sync::{Arc, Mutex, PoisonError, Weak};

use vault_core::backup::{self, Needs, Remote, RemoteError, RunReport};
use vault_core::media::location::WithoutLocation;
use vault_core::media::mp4::{Mp4Info, TrackKind};
use vault_core::store::{DocumentFields, ImportRequest};
use vault_core::{CoreError, DeviceKey, PlatformKey, VaultStore};

use crate::api::vault::{parse_item, VaultError};
use crate::documents::Session;
use crate::recording::Recording;
use crate::safe_copy;
use crate::shared::SharedStore;

static ACTIVE: Mutex<Weak<SharedStore>> = Mutex::new(Weak::new());

/// The video being recorded, if any. There is one camera screen.
static RECORDING: Mutex<Option<Recording>> = Mutex::new(None);

/// The key in this device's secure hardware, if it has one.
static DEVICE_KEY: Mutex<Option<Arc<dyn DeviceKey>>> = Mutex::new(None);

/// Sets it for stores opened from now on.
pub(crate) fn set_device_key(key: Arc<dyn DeviceKey>) {
    *DEVICE_KEY.lock().unwrap_or_else(PoisonError::into_inner) = Some(key);
}

pub(crate) fn device_key() -> Option<Arc<dyn DeviceKey>> {
    DEVICE_KEY
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .clone()
}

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

/// The time until the next lock, which whatever adds something needs, so that
/// it can't end in a vault opened later.
pub(crate) fn session() -> Result<Session, VaultError> {
    active()?.session()
}

/// Encrypts `input` into the open vault as a new item and returns its id.
pub(crate) fn import(
    session: Session,
    input: impl Read,
    request: ImportRequest,
) -> Result<String, VaultError> {
    Ok(active()?.import(session, input, request)?.to_hex())
}

/// Same for a JPEG from the camera, leaving out where it was taken.
pub(crate) fn import_without_location(
    session: Session,
    input: impl Read,
    request: ImportRequest,
) -> Result<String, VaultError> {
    import(session, WithoutLocation::new(input), request)
}

/// Starts a video in the open vault. One that was still running is dropped.
pub(crate) fn start_recording(
    session: Session,
    request: ImportRequest,
    info: Mp4Info,
) -> Result<(), VaultError> {
    let mut current = RECORDING.lock().unwrap_or_else(PoisonError::into_inner);
    *current = None;
    *current = Some(Recording::start(active()?, session, request, info)?);
    Ok(())
}

/// Adds an encoded frame to it.
pub(crate) fn record_sample(
    track: TrackKind,
    data: &[u8],
    time: i64,
    keyframe: bool,
) -> Result<(), VaultError> {
    let mut current = RECORDING.lock().unwrap_or_else(PoisonError::into_inner);
    let recording = current.as_mut().ok_or(VaultError::Internal)?;
    Ok(recording.write_sample(track, data, time, keyframe)?)
}

/// Completes it and returns the new item's id.
pub(crate) fn finish_recording() -> Result<String, VaultError> {
    let recording = RECORDING
        .lock()
        .unwrap_or_else(PoisonError::into_inner)
        .take();
    recording.ok_or(VaultError::Internal)?.finish()
}

/// Drops it, if there is one. Nothing of it is kept.
pub(crate) fn cancel_recording() {
    *RECORDING.lock().unwrap_or_else(PoisonError::into_inner) = None;
}

/// Adds a photo (JPEG or PNG) to the scan and returns the new page's id.
pub(crate) fn add_scan_page(session: Session, photo: &[u8]) -> Result<u32, VaultError> {
    active()?.add_scan_page(session, photo)
}

/// Adds the picture of the next page of a PDF, before [`import_pdf`].
pub(crate) fn add_pdf_page(session: Session, jpeg: &[u8]) -> Result<(), VaultError> {
    active()?.add_pdf_page(session, jpeg)
}

/// Encrypts a PDF into the open vault, with those pictures, and returns the
/// new document's id.
pub(crate) fn import_pdf(
    session: Session,
    input: impl Read,
    mut request: ImportRequest,
) -> Result<String, VaultError> {
    request.document = Some(DocumentFields::default());
    Ok(active()?.import_pdf(session, input, request)?.to_hex())
}

/// Drops the pictures added so far.
pub(crate) fn clear_pdf() {
    if let Ok(store) = active() {
        store.clear_pdf();
    }
}

/// Finishes the copy that Dart made and keeps it for other apps, which read
/// it by `token`. Returns its size.
pub(crate) fn share_copy(copy: u32, token: i64, as_pdf: bool) -> Result<u64, VaultError> {
    let store = active()?;
    safe_copy::share(&store, copy, token, as_pdf)
}

/// Gives an item a thumbnail made from a JPEG.
pub(crate) fn set_thumbnail(id: &str, jpeg: &[u8]) -> Result<(), VaultError> {
    let id = parse_item(id)?;
    with_store(|s| s.set_thumbnail(id, jpeg))
}

/// An item's plaintext size in bytes.
pub(crate) fn item_size(id: &str) -> Result<u64, VaultError> {
    Ok(active()?.read()?.get(parse_item(id)?)?.size)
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

// Backups run in the background, without Dart and with the vault locked, so
// these take the root directory and use no store.

// What Kotlin and Swift return and get for backups. They must match
// `BackupRemote.kt` and `BackupRemote.swift`.
pub(crate) const BACKUP_OK: i32 = 0;
pub(crate) const BACKUP_UNAVAILABLE: i32 = 1;
pub(crate) const BACKUP_STOPPED: i32 = 2;
pub(crate) const BACKUP_SIGN_IN: i32 = 3;
pub(crate) const BACKUP_FULL: i32 = 4;
pub(crate) const BACKUP_FAILED: i32 = 5;
pub(crate) const BACKUP_NOT_FOUND: i32 = 6;

pub(crate) fn backup_status(error: CoreError) -> i32 {
    match error {
        CoreError::Remote(RemoteError::Unavailable) | CoreError::BackupBusy => BACKUP_UNAVAILABLE,
        CoreError::Remote(RemoteError::Cancelled) | CoreError::Locked => BACKUP_STOPPED,
        CoreError::Remote(RemoteError::SignIn) => BACKUP_SIGN_IN,
        CoreError::Remote(RemoteError::Full) => BACKUP_FULL,
        CoreError::BackupNotFound => BACKUP_NOT_FOUND,
        _ => BACKUP_FAILED,
    }
}

pub(crate) fn remote_result(status: i32) -> Result<(), RemoteError> {
    Err(match status {
        BACKUP_OK => return Ok(()),
        BACKUP_UNAVAILABLE => RemoteError::Unavailable,
        BACKUP_STOPPED => RemoteError::Cancelled,
        BACKUP_SIGN_IN => RemoteError::SignIn,
        BACKUP_FULL => RemoteError::Full,
        _ => RemoteError::Failed,
    })
}

/// What the vaults under `root` need for their next backup.
pub(crate) fn backup_needs(root: &Path) -> Result<Needs, CoreError> {
    backup::needs(root)
}

/// Whether there is something to upload or delete.
pub(crate) fn backup_pending(root: &Path) -> Result<bool, CoreError> {
    backup::pending(root)
}

/// Uploads what is new, for every vault with backup on.
pub(crate) fn run_backup(
    root: &Path,
    metered: bool,
    remote: &mut dyn Remote,
) -> Result<RunReport, CoreError> {
    backup::run(root, metered, remote)
}

/// First step of a restore: downloads what is needed to try a secret.
pub(crate) fn fetch_backups(root: &Path, remote: &mut dyn Remote) -> Result<(), CoreError> {
    backup::fetch_heads(root, remote)
}

/// Third step, after Dart opened the backup: downloads and verifies its
/// content. Returns how many items are damaged.
pub(crate) fn download_backup(remote: &mut dyn Remote) -> Result<usize, CoreError> {
    let mut outcome = Err(CoreError::Locked);
    // `VaultError` is too coarse for what the user should do next.
    let _ = active()
        .map_err(|_| CoreError::Locked)?
        .with_restore(|opened| {
            outcome = opened.download(remote).map(|r| r.damaged_items);
            Ok(())
        })
        .map_err(|_| outcome = Err(CoreError::Locked));
    outcome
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
    use vault_core::backup::{RemoteError, RemoteFile};
    use vault_core::store::ItemType;

    use super::*;
    use crate::api::vault::VaultApi;

    /// Storage that is never there.
    struct Nowhere;

    impl Remote for Nowhere {
        fn list(&mut self) -> Result<Vec<RemoteFile>, RemoteError> {
            Err(RemoteError::Unavailable)
        }
        fn upload(&mut self, _: &str, _: &Path) -> Result<(), RemoteError> {
            Err(RemoteError::Unavailable)
        }
        fn download(&mut self, _: &str, _: &Path, _: u64) -> Result<(), RemoteError> {
            Err(RemoteError::Unavailable)
        }
        fn delete(&mut self, _: &str) -> Result<(), RemoteError> {
            Err(RemoteError::Unavailable)
        }
    }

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

        // The camera too.
        assert_eq!(finish_recording(), Err(VaultError::Internal));
        assert_eq!(
            record_sample(TrackKind::Video, b"x", 0, true),
            Err(VaultError::Internal)
        );
        let photo = ImportRequest::new("a.jpg", ItemType::Photo, 0);
        assert_eq!(
            import_without_location(session().expect("session"), &b"not a jpeg"[..], photo),
            Err(VaultError::Storage)
        );

        // And documents.
        assert_eq!(
            session().and_then(|s| add_scan_page(s, b"not a photo")),
            Err(VaultError::InvalidInput)
        );
        let vault = session().expect("session");
        let pdf = || ImportRequest::new("a.pdf", ItemType::Document, 0);
        add_pdf_page(vault, b"dropped").expect("page");
        clear_pdf();
        assert_eq!(
            import_pdf(vault, &b"%PDF-"[..], pdf()),
            Err(VaultError::InvalidInput)
        );
        add_pdf_page(vault, b"picture").expect("page");
        let document = import_pdf(vault, &b"%PDF-"[..], pdf()).expect("import");
        assert_eq!(api.read_page(document, 0), Ok(b"picture".to_vec()));

        // Media goes the same way.
        let request = || ImportRequest::new("a.mp4", ItemType::Video, 0);
        let item = import(vault, &b"video bytes"[..], request()).expect("import");
        api.verify(item.clone()).expect("verify");
        assert_eq!(item_size(&item), Ok(11));
        assert_eq!(
            set_thumbnail(&item, b"not an image"),
            Err(VaultError::InvalidInput)
        );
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
        assert_eq!(import(vault, &b"x"[..], request()), Err(VaultError::Locked));
        assert_eq!(session(), Err(VaultError::Locked));

        // Restoring needs a backup that Dart opened, and a cancelled one is
        // gone.
        let mut nowhere = Nowhere;
        assert_eq!(download_backup(&mut nowhere), Err(CoreError::Locked));
        assert_eq!(api.finish_restore(false, true), Err(VaultError::Locked));

        // Once Dart drops the handle, biometric unlock finds no store.
        drop(api);
        assert_eq!(unlock_with_platform_key(&key), Err(VaultError::Internal));
    }
}
