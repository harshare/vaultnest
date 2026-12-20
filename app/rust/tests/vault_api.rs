//! Tests for the Dart-facing vault API, run on the host without Dart.
//! They use the real mobile KDF parameters, so each unlock takes a moment.
//! The store is process-wide, so tests take `serial()` to run one at a time.

use std::io::Cursor;
use std::path::Path;
use std::sync::{Mutex, MutexGuard, PoisonError};

use tempfile::TempDir;
use vault_bridge::api::vault::{
    create_vault, import_photo, is_unlocked, list_photos, lock, open_store, read_item,
    read_thumbnail, unlock, vault_count, VaultError,
};

const PASS: &[u8] = b"correct horse battery staple";

static SERIAL: Mutex<()> = Mutex::new(());

/// Takes the test lock and opens a fresh store in a new temp dir.
fn fresh_store() -> (MutexGuard<'static, ()>, TempDir) {
    let guard = SERIAL.lock().unwrap_or_else(PoisonError::into_inner);
    let dir = tempfile::tempdir().expect("tempdir");
    open_store(dir.path().to_string_lossy().into_owned()).expect("open");
    (guard, dir)
}

fn png(width: u32, height: u32) -> Vec<u8> {
    let img = image::RgbImage::from_fn(width, height, |x, y| {
        image::Rgb([(x % 256) as u8, (y % 256) as u8, 128])
    });
    let mut out = Cursor::new(Vec::new());
    img.write_to(&mut out, image::ImageFormat::Png)
        .expect("encode png");
    out.into_inner()
}

fn all_file_bytes(root: &Path) -> Vec<(String, Vec<u8>)> {
    let mut out = Vec::new();
    let mut stack = vec![root.to_path_buf()];
    while let Some(dir) = stack.pop() {
        for entry in std::fs::read_dir(dir).expect("read_dir") {
            let path = entry.expect("entry").path();
            if path.is_dir() {
                stack.push(path);
            } else {
                let name = path.to_string_lossy().into_owned();
                out.push((name, std::fs::read(&path).expect("read")));
            }
        }
    }
    out
}

#[test]
fn create_import_list_read_lock_unlock() {
    let (_serial, dir) = fresh_store();
    assert_eq!(vault_count(), Ok(0));
    assert!(!is_unlocked());

    let words = create_vault(PASS.to_vec()).expect("create");
    assert_eq!(words.len(), 24);
    assert!(is_unlocked(), "create leaves the new vault unlocked");
    assert_eq!(vault_count(), Ok(1));
    assert_eq!(list_photos(), Ok(vec![]));

    let photo = png(640, 480);
    let id = import_photo(
        "holiday.png".to_string(),
        Some(1_700_000_000),
        photo.clone(),
    )
    .expect("import");
    assert_eq!(id.len(), 32);

    let photos = list_photos().expect("list");
    assert_eq!(photos.len(), 1);
    assert_eq!(photos[0].id, id);
    assert_eq!(photos[0].created_at, 1_700_000_000);
    assert!(photos[0].has_thumbnail);

    assert_eq!(read_item(id.clone()), Ok(photo.clone()));
    let thumb = read_thumbnail(id.clone())
        .expect("thumbnail")
        .expect("has thumbnail");
    assert_eq!(&thumb[..3], &[0xFF, 0xD8, 0xFF], "thumbnail is a JPEG");

    lock();
    assert!(!is_unlocked());
    assert_eq!(list_photos(), Err(VaultError::Locked));
    assert_eq!(read_item(id.clone()), Err(VaultError::Locked));
    assert_eq!(read_thumbnail(id.clone()), Err(VaultError::Locked));
    assert_eq!(
        import_photo("x.png".to_string(), None, png(4, 4)),
        Err(VaultError::Locked)
    );

    // Reopening the store (as after an app restart) starts locked.
    open_store(dir.path().to_string_lossy().into_owned()).expect("reopen");
    assert!(!is_unlocked());
    unlock(PASS.to_vec()).expect("unlock");
    assert_eq!(read_item(id), Ok(photo));
    lock();
}

#[test]
fn wrong_and_empty_passphrases() {
    let (_serial, _dir) = fresh_store();
    assert_eq!(
        unlock(PASS.to_vec()),
        Err(VaultError::WrongPassphrase),
        "no vault yet"
    );
    create_vault(PASS.to_vec()).expect("create");
    lock();

    assert_eq!(
        unlock(b"correct horse battery stapler".to_vec()),
        Err(VaultError::WrongPassphrase)
    );
    assert!(!is_unlocked());
    assert_eq!(unlock(Vec::new()), Err(VaultError::EmptyPassphrase));
    assert_eq!(create_vault(Vec::new()), Err(VaultError::EmptyPassphrase));
    assert_eq!(
        create_vault(PASS.to_vec()),
        Err(VaultError::PassphraseInUse)
    );
    assert_eq!(vault_count(), Ok(1));
}

#[test]
fn bad_ids_and_names() {
    let (_serial, _dir) = fresh_store();
    create_vault(PASS.to_vec()).expect("create");

    assert_eq!(
        read_item("not-an-id".to_string()),
        Err(VaultError::InvalidInput)
    );
    assert_eq!(read_item("00".repeat(16)), Err(VaultError::NotFound));
    assert_eq!(read_thumbnail("00".repeat(16)), Err(VaultError::NotFound));
    assert_eq!(
        import_photo("  ".to_string(), None, png(4, 4)),
        Err(VaultError::InvalidInput)
    );
    lock();
}

#[test]
fn non_image_photo_is_stored_without_thumbnail() {
    let (_serial, _dir) = fresh_store();
    create_vault(PASS.to_vec()).expect("create");
    let id =
        import_photo("broken.jpg".to_string(), None, b"not an image".to_vec()).expect("import");
    assert_eq!(read_thumbnail(id.clone()), Ok(None));
    assert!(!list_photos().expect("list")[0].has_thumbnail);
    assert_eq!(read_item(id), Ok(b"not an image".to_vec()));
    lock();
}

#[test]
fn nothing_readable_on_disk() {
    let (_serial, dir) = fresh_store();
    create_vault(PASS.to_vec()).expect("create");
    let photo = png(64, 64);
    import_photo("secret-name.png".to_string(), None, photo.clone()).expect("import");
    lock();

    for (path, bytes) in all_file_bytes(dir.path()) {
        assert!(!path.contains("secret-name"), "name in a path");
        let found = |needle: &[u8]| bytes.windows(needle.len()).any(|w| w == needle);
        assert!(!found(b"secret-name"), "name stored in plaintext");
        assert!(!found(&photo[..32]), "photo stored in plaintext");
        assert!(!found(b"\x89PNG"), "PNG signature on disk");
    }
}
