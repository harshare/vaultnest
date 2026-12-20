//! Vault API surface for Dart. Never return or log key material or plaintext
//! file names from here.
//!
//! Dart holds no keys and no handle to them: the one [`vault_core::VaultStore`]
//! lives in Rust (`crate::store`), and Dart refers to items only by random
//! ids. What does cross into Dart is listed in `docs/architecture.md`
//! ("Bridge API"): the recovery phrase once at creation, and decrypted
//! thumbnails and photos for display, in memory only. Inputs from Dart
//! (passphrases, photo bytes) are zeroized here once used.
//!
//! Functions without `#[frb(sync)]` run on a Rust worker thread, never on
//! the UI isolate: key derivation, import, decryption and thumbnails.

use std::time::{SystemTime, UNIX_EPOCH};

use flutter_rust_bridge::frb;
use vault_core::store::{ImportRequest, ItemId, ItemType, ListFilter};
use vault_core::{CoreError, KdfParams};
use zeroize::Zeroizing;

use crate::store;

/// Called once by the generated Dart `RustLib.init()`.
#[frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

/// Version of `vault_core`, for the diagnostics screen.
#[frb(sync)]
pub fn core_version() -> String {
    vault_core::VERSION.to_string()
}

/// Why a vault call failed. Carries no data, so it can never leak plaintext,
/// keys or names into Dart logs or crash output.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VaultError {
    /// No vault opens with that passphrase.
    WrongPassphrase,
    /// The passphrase is empty.
    EmptyPassphrase,
    /// Another vault here already opens with that passphrase.
    PassphraseInUse,
    /// [`open_store`] has not been called.
    NotOpen,
    /// The call needs an unlocked vault.
    Locked,
    /// No item with that id in the unlocked vault.
    NotFound,
    /// An argument was invalid (bad id, empty name).
    InvalidInput,
    /// Stored data is corrupted, tampered with or from an unknown version.
    Corrupted,
    /// Reading or writing the vault's files failed.
    Storage,
    /// Any other failure.
    Internal,
}

impl From<CoreError> for VaultError {
    fn from(err: CoreError) -> Self {
        match err {
            CoreError::Decrypt => Self::WrongPassphrase,
            CoreError::EmptyPassphrase => Self::EmptyPassphrase,
            CoreError::PassphraseInUse => Self::PassphraseInUse,
            CoreError::Locked => Self::Locked,
            CoreError::NotFound => Self::NotFound,
            CoreError::InvalidInput => Self::InvalidInput,
            CoreError::Malformed | CoreError::UnsupportedVersion(_) => Self::Corrupted,
            CoreError::Io(_) => Self::Storage,
            CoreError::Encrypt
            | CoreError::Kdf
            | CoreError::InvalidRecoveryPhrase
            | CoreError::InvalidKeyLength
            | CoreError::NoPlatformSlot => Self::Internal,
        }
    }
}

/// A photo in the unlocked vault, as the grid needs it. No name or other
/// metadata beyond what the grid shows.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PhotoSummary {
    /// Opaque item id (32 hex characters, random). Not secret.
    pub id: String,
    /// When the photo was taken or imported, as Unix seconds.
    pub created_at: i64,
    /// Whether the vault has a thumbnail for it.
    pub has_thumbnail: bool,
}

/// Opens the store under `root_dir` (the app's private storage). Call once
/// at startup. Calling it again locks any open vault.
pub fn open_store(root_dir: String) -> Result<(), VaultError> {
    store::open(root_dir.into())
}

/// Number of vaults in this install. Not secret: the directories are
/// visible on disk. The app uses it to choose between create and unlock.
pub fn vault_count() -> Result<u32, VaultError> {
    let count = store::with_store(|s| s.vault_count())?;
    u32::try_from(count).map_err(|_| VaultError::Internal)
}

/// Creates a vault with `passphrase` (UTF-8 bytes) and unlocks it. Returns
/// the 24-word recovery phrase, to show to the user once; it is not stored.
pub fn create_vault(passphrase: Vec<u8>) -> Result<Vec<String>, VaultError> {
    let passphrase = Zeroizing::new(passphrase);
    let words = store::with_store(|s| {
        let created = s.create_vault(&passphrase, KdfParams::MOBILE)?;
        s.unlock(&passphrase)?;
        Ok(created.recovery_phrase.to_words())
    })?;
    Ok(words.split(' ').map(str::to_owned).collect())
}

/// Unlocks whichever vault `passphrase` (UTF-8 bytes) opens, locking any
/// open vault first. A wrong passphrase gives [`VaultError::WrongPassphrase`].
pub fn unlock(passphrase: Vec<u8>) -> Result<(), VaultError> {
    let passphrase = Zeroizing::new(passphrase);
    store::with_store(|s| s.unlock(&passphrase).map(|_| ()))
}

/// Locks: the master key and all decrypted metadata are zeroized. Safe to
/// call at any time. Runs on the calling thread, so it waits for any vault
/// call in progress (for example an unlock) to finish first.
#[frb(sync)]
pub fn lock() {
    store::lock();
}

/// Whether a vault is unlocked. Waits for any vault call in progress.
#[frb(sync)]
pub fn is_unlocked() -> bool {
    store::is_unlocked()
}

/// Encrypts a photo into the unlocked vault. JPEG and PNG get an encrypted
/// thumbnail. `name` is stored only inside the sealed record. `created_at`
/// is Unix seconds; `None` means now. Returns the item id.
pub fn import_photo(
    name: String,
    created_at: Option<i64>,
    bytes: Vec<u8>,
) -> Result<String, VaultError> {
    let bytes = Zeroizing::new(bytes);
    let request = ImportRequest {
        name,
        item_type: ItemType::Photo,
        created_at: created_at.unwrap_or_else(now),
        album: None,
        document: None,
        ocr_text: None,
        thumbnail: None,
    };
    let id = store::with_store(|s| s.import(&bytes[..], request))?;
    Ok(id.to_hex())
}

/// Photos in the unlocked vault, newest first.
pub fn list_photos() -> Result<Vec<PhotoSummary>, VaultError> {
    let filter = ListFilter {
        item_type: Some(ItemType::Photo),
        ..ListFilter::default()
    };
    let items = store::with_store(|s| s.list(filter))?;
    Ok(items
        .iter()
        .map(|meta| PhotoSummary {
            id: meta.id.to_hex(),
            created_at: meta.created_at,
            has_thumbnail: meta.thumbnail_blob.is_some(),
        })
        .collect())
}

/// The decrypted thumbnail (JPEG, at most 256 px), if the item has one.
/// For display only; Dart keeps it in memory only.
pub fn read_thumbnail(item_id: String) -> Result<Option<Vec<u8>>, VaultError> {
    let id = ItemId::from_hex(&item_id)?;
    let thumb = store::with_store(|s| s.read_thumbnail(id))?;
    Ok(thumb.map(|t| t.to_vec()))
}

/// The decrypted content of an item, returned only after the whole file
/// verifies. For display only; Dart keeps it in memory only.
pub fn read_item(item_id: String) -> Result<Vec<u8>, VaultError> {
    let id = ItemId::from_hex(&item_id)?;
    // On error the partial plaintext is zeroized and nothing is returned.
    let mut plaintext = Zeroizing::new(Vec::new());
    store::with_store(|s| s.read_stream(id, &mut *plaintext))?;
    Ok(plaintext.to_vec())
}

fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .ok()
        .and_then(|d| i64::try_from(d.as_secs()).ok())
        .unwrap_or(0)
}
