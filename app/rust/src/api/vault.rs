//! Vault API surface for Dart. Thin wrappers over `vault_core`; no crypto
//! logic lives here. Never log key material, plaintext or file names.
//!
//! Every function without `#[frb(sync)]` runs on flutter_rust_bridge's Rust
//! thread pool, so key derivation, encryption, decryption and thumbnails
//! never block the Dart UI isolate.

use std::fs::File;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::sync::{Arc, RwLock};

use flutter_rust_bridge::frb;
use vault_core::store::{
    self, AlbumId, DocumentFields, ImportRequest, ItemId, ItemMeta, ItemType, ListFilter,
};
use vault_core::strength::{self, Strength};
use vault_core::{CoreError, KdfParams, RecoveryPhrase, VaultStore};
use zeroize::Zeroize;

use crate::frb_generated::StreamSink;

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

/// Errors surfaced to Dart. Deliberately coarse: never says which secret
/// was wrong or why decryption failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum VaultError {
    /// No vault is unlocked.
    Locked,
    /// Wrong passphrase, recovery phrase or platform key; or the data was
    /// tampered with.
    WrongSecretOrCorrupted,
    /// The recovery phrase is not 24 valid words.
    InvalidRecoveryPhrase,
    /// The passphrase is empty.
    EmptyPassphrase,
    /// Another vault already uses this passphrase.
    PassphraseInUse,
    /// Too many wrong passphrases; see [`VaultApi::unlock_delay_seconds`].
    TooManyAttempts,
    /// No such item or album.
    NotFound,
    /// Invalid argument (empty name, bad id).
    InvalidInput,
    /// Storage read/write failed.
    Storage,
    /// Anything else.
    Internal,
}

impl From<CoreError> for VaultError {
    fn from(e: CoreError) -> Self {
        match e {
            CoreError::Locked => Self::Locked,
            CoreError::Decrypt | CoreError::Malformed | CoreError::UnsupportedVersion(_) => {
                Self::WrongSecretOrCorrupted
            }
            CoreError::InvalidRecoveryPhrase => Self::InvalidRecoveryPhrase,
            CoreError::EmptyPassphrase => Self::EmptyPassphrase,
            CoreError::PassphraseInUse => Self::PassphraseInUse,
            CoreError::TooManyAttempts => Self::TooManyAttempts,
            CoreError::NotFound => Self::NotFound,
            CoreError::InvalidInput | CoreError::InvalidKeyLength => Self::InvalidInput,
            CoreError::Io(_) => Self::Storage,
            CoreError::Encrypt
            | CoreError::Kdf
            | CoreError::NoPlatformSlot
            | CoreError::NotVerified => Self::Internal,
        }
    }
}

impl From<std::io::Error> for VaultError {
    fn from(_: std::io::Error) -> Self {
        Self::Storage
    }
}

/// How well a new PIN or passphrase resists guessing.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum SecretStrength {
    /// Shorter than the minimum, or (for a PIN) not only digits. Rejected.
    TooShort,
    /// Common or easy to guess. Rejected.
    Weak,
    /// Accepted. The best a short PIN can get.
    Fair,
    /// Accepted.
    Good,
    /// Accepted. Only a passphrase can reach this.
    Strong,
}

impl From<Strength> for SecretStrength {
    fn from(s: Strength) -> Self {
        match s {
            Strength::TooShort => Self::TooShort,
            Strength::Weak => Self::Weak,
            Strength::Fair => Self::Fair,
            Strength::Good => Self::Good,
            Strength::Strong => Self::Strong,
        }
    }
}

/// Rates a new PIN. Fast enough to run on every keystroke.
#[frb(sync)]
pub fn check_pin(pin: Vec<u8>) -> SecretStrength {
    rate(pin, strength::check_pin)
}

/// Rates a new unlock pattern (`pattern:0124678`; see
/// `vault_core::strength`).
#[frb(sync)]
pub fn check_pattern(pattern: Vec<u8>) -> SecretStrength {
    rate(pattern, strength::check_pattern)
}

/// Rates a new passphrase. Fast enough to run on every keystroke.
#[frb(sync)]
pub fn check_passphrase(passphrase: Vec<u8>) -> SecretStrength {
    rate(passphrase, strength::check_passphrase)
}

fn rate(mut secret: Vec<u8>, check: fn(&str) -> Strength) -> SecretStrength {
    let rating = std::str::from_utf8(&secret).map_or(Strength::TooShort, check);
    secret.zeroize();
    rating.into()
}

/// Kind of item.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum ItemKind {
    Photo,
    Video,
    Document,
    File,
}

impl From<ItemKind> for ItemType {
    fn from(k: ItemKind) -> Self {
        match k {
            ItemKind::Photo => ItemType::Photo,
            ItemKind::Video => ItemType::Video,
            ItemKind::Document => ItemType::Document,
            ItemKind::File => ItemType::File,
        }
    }
}

impl From<ItemType> for ItemKind {
    fn from(t: ItemType) -> Self {
        match t {
            ItemType::Photo => ItemKind::Photo,
            ItemType::Video => ItemKind::Video,
            ItemType::Document => ItemKind::Document,
            ItemType::File => ItemKind::File,
        }
    }
}

/// Document fields.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct DocumentInfo {
    pub doc_type: String,
    /// Unix seconds.
    pub expiry_date: Option<i64>,
    /// Already masked, e.g. "•••• 1234". Use [`mask_number`].
    pub masked_number: Option<String>,
}

/// One item's metadata.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultItem {
    pub id: String,
    pub kind: ItemKind,
    pub name: String,
    pub album_id: Option<String>,
    /// Unix seconds.
    pub created_at: i64,
    /// Plaintext size in bytes.
    pub size: i64,
    pub has_thumbnail: bool,
    pub document: Option<DocumentInfo>,
    pub ocr_text: Option<String>,
}

/// An album.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct VaultAlbum {
    pub id: String,
    pub name: String,
    pub created_at: i64,
}

/// What to import.
#[derive(Debug, Clone)]
pub struct ImportOptions {
    pub name: String,
    pub kind: ItemKind,
    /// Unix seconds.
    pub created_at: i64,
    pub album_id: Option<String>,
    pub document: Option<DocumentInfo>,
    pub ocr_text: Option<String>,
    /// JPEG/PNG preview rendered by the app (video, HEIC, PDF). Re-encoded.
    pub thumbnail: Option<Vec<u8>>,
}

/// Result of creating a vault.
#[derive(Debug, Clone)]
pub struct CreatedVault {
    pub vault_id: String,
    /// The 24 words. Show once, never store.
    pub recovery_words: String,
}

/// Masks a document number to its last 4 characters.
#[frb(sync)]
pub fn mask_number(number: String) -> String {
    store::mask_number(&number)
}

/// Wipes every file in `dir` (overwrite, sync, delete). Used for the video
/// playback directory on lock, on background and at launch.
pub fn wipe_plaintext_dir(dir: String) -> Result<u32, VaultError> {
    Ok(store::wipe_dir(Path::new(&dir))? as u32)
}

/// Handle to all vaults under one directory. Opaque to Dart.
#[frb(opaque)]
pub struct VaultApi {
    store: Arc<RwLock<VaultStore>>,
}

impl VaultApi {
    /// Opens the store under `root` (the app's private support directory).
    ///
    /// The store is also registered for biometric unlock, which reaches it
    /// from Kotlin over JNI (`crate::platform`), so the platform key never
    /// passes through Dart.
    pub fn open(root: String) -> Result<VaultApi, VaultError> {
        let store = Arc::new(RwLock::new(VaultStore::open(PathBuf::from(root))?));
        crate::platform::register(&store);
        Ok(VaultApi { store })
    }

    /// Creates a locked vault. `passphrase` is zeroized here; the caller
    /// should also clear its copy.
    pub fn create_vault(&self, mut passphrase: Vec<u8>) -> Result<CreatedVault, VaultError> {
        let result = self.write()?.create_vault(&passphrase, KdfParams::MOBILE);
        passphrase.zeroize();
        let created = result?;
        Ok(CreatedVault {
            vault_id: created.vault_id.to_hex(),
            recovery_words: created.recovery_phrase.to_words().to_string(),
        })
    }

    /// Number of vaults in this install.
    pub fn vault_count(&self) -> Result<u32, VaultError> {
        Ok(self.read()?.vault_count()? as u32)
    }

    /// Unlocks whichever vault the passphrase opens. Returns its id.
    pub fn unlock(&self, mut passphrase: Vec<u8>) -> Result<String, VaultError> {
        let result = self.write()?.unlock(&passphrase);
        passphrase.zeroize();
        Ok(result?.to_hex())
    }

    /// Unlocks with the 24-word recovery phrase.
    pub fn unlock_with_recovery_phrase(&self, mut words: String) -> Result<String, VaultError> {
        let phrase = RecoveryPhrase::parse(&words);
        words.zeroize();
        Ok(self
            .write()?
            .unlock_with_recovery_phrase(&phrase?)?
            .to_hex())
    }

    /// Seconds until [`VaultApi::unlock`] or [`VaultApi::verify_passphrase`]
    /// accepts another passphrase; 0 if it does now.
    pub fn unlock_delay_seconds(&self) -> Result<u32, VaultError> {
        Ok(self.read()?.unlock_delay())
    }

    /// Wrong passphrases entered since the previous unlock, to show to the
    /// user. 0 while locked.
    pub fn failed_attempts_before_unlock(&self) -> Result<u32, VaultError> {
        Ok(self.read()?.failed_attempts_before_unlock())
    }

    /// Checks the open vault's current passphrase, which allows one
    /// [`VaultApi::change_passphrase`].
    pub fn verify_passphrase(&self, mut passphrase: Vec<u8>) -> Result<(), VaultError> {
        let result = self
            .write()
            .and_then(|mut s| Ok(s.verify_passphrase(&passphrase)?));
        passphrase.zeroize();
        result
    }

    /// Replaces the open vault's passphrase. Needs
    /// [`VaultApi::verify_passphrase`] or an unlock with the recovery phrase
    /// first.
    pub fn change_passphrase(&self, mut passphrase: Vec<u8>) -> Result<(), VaultError> {
        let result = self
            .write()
            .and_then(|mut s| Ok(s.change_passphrase(&passphrase, KdfParams::MOBILE)?));
        passphrase.zeroize();
        result
    }

    /// Replaces the open vault's recovery phrase and returns the new 24
    /// words. Show once, never store. The old phrase stops working.
    pub fn renew_recovery_phrase(&self) -> Result<String, VaultError> {
        let phrase = self.write()?.renew_recovery_phrase()?;
        Ok(phrase.to_words().to_string())
    }

    /// Whether the user confirmed writing down the open vault's current
    /// recovery phrase.
    pub fn recovery_phrase_confirmed(&self) -> Result<bool, VaultError> {
        Ok(self.read()?.recovery_phrase_confirmed()?)
    }

    /// Records that the user wrote down the current recovery phrase.
    pub fn confirm_recovery_phrase(&self) -> Result<(), VaultError> {
        Ok(self.write()?.confirm_recovery_phrase()?)
    }

    // There is deliberately no unlock_with_platform_key or
    // enroll_platform_key here: the key goes Kotlin -> Rust over JNI
    // (`crate::android`), never through Dart.

    /// Whether the open vault has biometric unlock enrolled. Only the open
    /// vault is reported, so a decoy reveals nothing about other vaults.
    pub fn has_platform_key(&self) -> Result<bool, VaultError> {
        Ok(self.read()?.has_platform_key()?)
    }

    /// The open vault's id, if any. Used after a biometric unlock, which
    /// happens outside Dart.
    #[frb(sync)]
    pub fn current_vault_id(&self) -> Option<String> {
        self.store
            .read()
            .ok()
            .and_then(|s| s.current_vault())
            .map(|id| id.to_hex())
    }

    /// Removes the platform key slot.
    pub fn remove_platform_key(&self) -> Result<(), VaultError> {
        Ok(self.write()?.remove_platform_key()?)
    }

    /// Locks and zeroizes all keys, metadata and the search index.
    pub fn lock(&self) -> Result<(), VaultError> {
        self.write()?.lock();
        Ok(())
    }

    /// Whether a vault is unlocked. Cheap; runs on the calling isolate.
    #[frb(sync)]
    pub fn is_unlocked(&self) -> bool {
        self.store.read().map(|s| s.is_unlocked()).unwrap_or(false)
    }

    /// Imports a file the app can read by path (e.g. from a picker).
    pub fn import_file(
        &self,
        path: String,
        options: ImportOptions,
    ) -> Result<VaultItem, VaultError> {
        let request = to_request(options)?;
        let input = std::io::BufReader::new(File::open(path)?);
        let mut store = self.write()?;
        let id = store.import(input, request)?;
        Ok(to_item(&store.get(id)?))
    }

    /// Imports bytes already in memory (e.g. a camera capture or scan).
    pub fn import_bytes(
        &self,
        mut data: Vec<u8>,
        options: ImportOptions,
    ) -> Result<VaultItem, VaultError> {
        let request = to_request(options);
        let result = request.and_then(|request| {
            let mut store = self.write()?;
            let id = store.import(&data[..], request)?;
            Ok(to_item(&store.get(id)?))
        });
        data.zeroize();
        result
    }

    /// One item.
    pub fn get(&self, id: String) -> Result<VaultItem, VaultError> {
        Ok(to_item(&self.read()?.get(parse_item(&id)?)?))
    }

    /// Items, newest first, optionally filtered.
    pub fn list(
        &self,
        album_id: Option<String>,
        kind: Option<ItemKind>,
    ) -> Result<Vec<VaultItem>, VaultError> {
        let filter = ListFilter {
            album: album_id.as_deref().map(parse_album).transpose()?,
            item_type: kind.map(Into::into),
        };
        Ok(self.read()?.list(filter)?.iter().map(to_item).collect())
    }

    /// Prefix search over names, OCR text and document types.
    pub fn search(&self, query: String) -> Result<Vec<VaultItem>, VaultError> {
        Ok(self.read()?.search(&query)?.iter().map(to_item).collect())
    }

    /// Streams an item's plaintext to Dart in chunks of up to 64 KiB.
    ///
    /// The stream always finishes with exactly one event whose `end` is
    /// true: with `error` set on failure (locked, not found, tampered or
    /// truncated data), unset on success. The consumer must treat a stream
    /// without that final event, or with an error, as failed and discard
    /// everything received.
    ///
    /// Errors are not returned as `Err`: flutter_rust_bridge reports a
    /// stream function's `Err` outside the stream, so the Dart stream would
    /// end normally and partial plaintext would look complete.
    pub fn read_stream(&self, id: String, sink: StreamSink<ReadChunk>) {
        let result = parse_item(&id).and_then(|id| {
            let store = self.read()?;
            store.read_stream(id, SinkWriter(&sink))?;
            Ok(())
        });
        let _ = sink.add(ReadChunk {
            data: Vec::new(),
            error: result.err(),
            end: true,
        });
    }

    /// The decrypted thumbnail (JPEG), if any.
    pub fn read_thumbnail(&self, id: String) -> Result<Option<Vec<u8>>, VaultError> {
        let thumb = self.read()?.read_thumbnail(parse_item(&id)?)?;
        Ok(thumb.map(|t| t.to_vec()))
    }

    /// Decrypts an item to a plaintext file in `dir` for a platform player
    /// that needs a path (video). Returns the path. The app must wipe `dir`
    /// with [`wipe_plaintext_dir`] on lock, on background and at launch.
    pub fn export_for_playback(&self, id: String, dir: String) -> Result<String, VaultError> {
        let path = self
            .read()?
            .export_for_playback(parse_item(&id)?, Path::new(&dir))?;
        Ok(path.to_string_lossy().into_owned())
    }

    /// Deletes an item (best-effort secure overwrite).
    pub fn delete(&self, id: String) -> Result<(), VaultError> {
        Ok(self.write()?.delete(parse_item(&id)?)?)
    }

    /// Moves an item into an album, or out with `None`.
    pub fn set_item_album(&self, id: String, album_id: Option<String>) -> Result<(), VaultError> {
        let album = album_id.as_deref().map(parse_album).transpose()?;
        Ok(self.write()?.set_item_album(parse_item(&id)?, album)?)
    }

    /// Creates an album and returns its id.
    pub fn create_album(&self, name: String) -> Result<String, VaultError> {
        Ok(self.write()?.create_album(&name)?.to_hex())
    }

    /// Renames an album.
    pub fn rename_album(&self, id: String, name: String) -> Result<(), VaultError> {
        Ok(self.write()?.rename_album(parse_album(&id)?, &name)?)
    }

    /// Deletes an album; its items stay in the vault.
    pub fn delete_album(&self, id: String) -> Result<(), VaultError> {
        Ok(self.write()?.delete_album(parse_album(&id)?)?)
    }

    /// All albums, oldest first.
    pub fn list_albums(&self) -> Result<Vec<VaultAlbum>, VaultError> {
        Ok(self
            .read()?
            .list_albums()?
            .iter()
            .map(|a| VaultAlbum {
                id: a.id.to_hex(),
                name: a.name.clone(),
                created_at: a.created_at,
            })
            .collect())
    }

    fn read(&self) -> Result<std::sync::RwLockReadGuard<'_, VaultStore>, VaultError> {
        self.store.read().map_err(|_| VaultError::Internal)
    }

    fn write(&self) -> Result<std::sync::RwLockWriteGuard<'_, VaultStore>, VaultError> {
        self.store.write().map_err(|_| VaultError::Internal)
    }
}

/// One event of [`VaultApi::read_stream`].
#[derive(Debug, Clone)]
pub struct ReadChunk {
    /// Plaintext bytes (empty in the final event).
    pub data: Vec<u8>,
    /// Set in the final event if reading failed.
    pub error: Option<VaultError>,
    /// True only in the final event.
    pub end: bool,
}

/// Forwards plaintext chunks to Dart.
struct SinkWriter<'a>(&'a StreamSink<ReadChunk>);

impl Write for SinkWriter<'_> {
    fn write(&mut self, buf: &[u8]) -> std::io::Result<usize> {
        self.0
            .add(ReadChunk {
                data: buf.to_vec(),
                error: None,
                end: false,
            })
            .map_err(|_| std::io::Error::from(std::io::ErrorKind::BrokenPipe))?;
        Ok(buf.len())
    }

    fn flush(&mut self) -> std::io::Result<()> {
        Ok(())
    }
}

fn parse_item(id: &str) -> Result<ItemId, VaultError> {
    ItemId::from_hex(id).map_err(|_| VaultError::InvalidInput)
}

fn parse_album(id: &str) -> Result<AlbumId, VaultError> {
    AlbumId::from_hex(id).map_err(|_| VaultError::InvalidInput)
}

fn to_request(o: ImportOptions) -> Result<ImportRequest, VaultError> {
    let mut request = ImportRequest::new(o.name, o.kind.into(), o.created_at);
    request.album = o.album_id.as_deref().map(parse_album).transpose()?;
    request.document = o.document.map(|d| DocumentFields {
        doc_type: d.doc_type,
        expiry_date: d.expiry_date,
        masked_number: d.masked_number,
    });
    request.ocr_text = o.ocr_text;
    request.thumbnail = o.thumbnail;
    Ok(request)
}

fn to_item(m: &ItemMeta) -> VaultItem {
    VaultItem {
        id: m.id.to_hex(),
        kind: m.item_type.into(),
        name: m.name.clone(),
        album_id: m.album.map(|a| a.to_hex()),
        created_at: m.created_at,
        size: i64::try_from(m.size).unwrap_or(i64::MAX),
        has_thumbnail: m.thumbnail_blob.is_some(),
        document: m.document.as_ref().map(|d| DocumentInfo {
            doc_type: d.doc_type.clone(),
            expiry_date: d.expiry_date,
            masked_number: d.masked_number.clone(),
        }),
        ocr_text: m.ocr_text.clone(),
    }
}
