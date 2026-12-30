//! Vault API surface for Dart. Thin wrappers over `vault_core`; no crypto
//! logic lives here. Never log key material, plaintext or file names.
//!
//! Every function without `#[frb(sync)]` runs on flutter_rust_bridge's Rust
//! thread pool, so key derivation, encryption, decryption and thumbnails
//! never block the Dart UI isolate.

use std::fs::File;
use std::io::Write;
use std::path::PathBuf;
use std::sync::{Arc, RwLockReadGuard, RwLockWriteGuard};

use flutter_rust_bridge::frb;
use vault_core::backup::{self, RestoreSecret};
use vault_core::store::{AlbumId, ImportRequest, ItemId, ItemMeta, ItemType, ListFilter};
use vault_core::strength::{self, Strength};
use vault_core::{CoreError, DeviceKeyError, KdfParams, RecoveryPhrase, VaultStore};
use zeroize::{Zeroize, Zeroizing};

use crate::api::expiry::ExpirySettings;
use crate::frb_generated::StreamSink;
use crate::shared::SharedStore;

/// Limit of [`VaultApi::read_start`].
const MAX_START: u64 = 4 * 1024 * 1024;

/// `Debug` for types that hold names, text or secrets: says only the type.
macro_rules! redacted_debug {
    ($($name:ident),+ $(,)?) => {$(
        impl core::fmt::Debug for $name {
            fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str(concat!(stringify!($name), "([REDACTED])"))
            }
        }
    )+};
}
pub(crate) use redacted_debug;

redacted_debug!(
    DocumentInfo,
    VaultItem,
    VaultAlbum,
    ImportOptions,
    CreatedVault,
    ReadChunk,
);

/// Called once by the generated Dart `RustLib.init()`.
#[frb(init)]
pub fn init_app() {
    // Not flutter_rust_bridge's defaults: they log every level and the text
    // of panics, which can quote what was being worked on.
    std::panic::set_hook(Box::new(crate::panics::note));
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
    /// The key in this phone's secure hardware is gone, so the passphrase
    /// can't work any more. The recovery phrase does.
    DeviceKeyLost,
    /// It doesn't work right now.
    DeviceKeyUnavailable,
    /// No such item or album.
    NotFound,
    /// Items in the vault can't be read, so it isn't backed up.
    BackupDamaged,
    /// The backed up vault is already on this phone.
    AlreadyRestored,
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
            CoreError::DeviceKey(DeviceKeyError::Lost) => Self::DeviceKeyLost,
            CoreError::DeviceKey(DeviceKeyError::Unavailable) => Self::DeviceKeyUnavailable,
            CoreError::NotFound => Self::NotFound,
            CoreError::BackupDamaged => Self::BackupDamaged,
            CoreError::AlreadyRestored => Self::AlreadyRestored,
            CoreError::InvalidInput | CoreError::InvalidKeyLength => Self::InvalidInput,
            CoreError::Io(_) => Self::Storage,
            CoreError::Encrypt
            | CoreError::Kdf
            | CoreError::NoPlatformSlot
            | CoreError::NotVerified
            | CoreError::Remote(_)
            | CoreError::BackupBusy
            | CoreError::BackupNotFound => Self::Internal,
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

/// Rates a new unlock pattern (`pattern5:bfgmlqr`; see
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

/// Which of the typed recovery words are not on the list, counted from 0. The
/// list is public, so this says nothing about any vault.
#[frb(sync)]
pub fn unknown_recovery_words(mut words: String) -> Vec<u32> {
    let unknown = RecoveryPhrase::unknown_words(&words);
    words.zeroize();
    unknown.into_iter().map(|i| i as u32).collect()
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

/// A document as lists show it.
#[derive(Clone, PartialEq, Eq)]
pub struct DocumentInfo {
    pub doc_type: String,
    pub holder: Option<String>,
    /// Day of expiry as Unix seconds (midnight UTC).
    pub expiry_date: Option<i64>,
    /// E.g. "•••• 1234". `VaultApi::document_details` has it in full.
    pub masked_number: Option<String>,
    pub page_count: u32,
    /// Pages whose text can't be searched yet.
    pub unread_pages: u32,
    /// Whether the user should look at what was read from the pages.
    pub unchecked: bool,
}

/// One item's metadata.
#[derive(Clone, PartialEq, Eq)]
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
#[derive(Clone, PartialEq, Eq)]
pub struct VaultAlbum {
    pub id: String,
    pub name: String,
    pub created_at: i64,
}

/// What to import.
#[derive(Clone)]
pub struct ImportOptions {
    pub name: String,
    pub kind: ItemKind,
    /// Unix seconds.
    pub created_at: i64,
    pub album_id: Option<String>,
    pub ocr_text: Option<String>,
    /// JPEG/PNG preview rendered by the app (video, HEIC, PDF). Re-encoded.
    pub thumbnail: Option<Vec<u8>>,
}

/// Result of creating a vault.
#[derive(Clone)]
pub struct CreatedVault {
    pub vault_id: String,
    /// The 24 words. Show once, never store.
    pub recovery_words: String,
}

/// Why backups are not going through, or something the user should know.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum BackupProblem {
    /// Sign in or give permission again.
    SignIn,
    /// The backup storage is full.
    StorageFull,
    /// Another phone has backed up this vault since. Waits for
    /// [`VaultApi::take_over_backup`].
    OtherPhone,
    /// Items in the vault can't be read. The last good backup is kept.
    Damaged,
    /// The stored backup was older than the last one made here, and was
    /// replaced. A warning, until [`VaultApi::dismiss_backup_warning`].
    RolledBack,
    /// Anything else.
    Failed,
}

impl From<backup::BackupProblem> for BackupProblem {
    fn from(p: backup::BackupProblem) -> Self {
        match p {
            backup::BackupProblem::SignIn => Self::SignIn,
            backup::BackupProblem::StorageFull => Self::StorageFull,
            backup::BackupProblem::OtherPhone => Self::OtherPhone,
            backup::BackupProblem::Damaged => Self::Damaged,
            backup::BackupProblem::RolledBack => Self::RolledBack,
            backup::BackupProblem::Failed => Self::Failed,
        }
    }
}

/// Backup of the open vault.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupStatus {
    pub wifi_only: bool,
    /// Whether the PIN, pattern or passphrase opens the backup, besides the
    /// recovery phrase.
    pub passphrase_opens: bool,
    /// When the newest complete backup was made, as a restore shows it. Unix
    /// seconds.
    pub last_backup: Option<i64>,
    /// When it was last found complete, with nothing new to add. Unix seconds.
    pub last_checked: Option<i64>,
    /// Bytes stored.
    pub size: i64,
    /// Whether something waits to be uploaded.
    pub pending: bool,
    /// Turned off, but not deleted yet.
    pub deleting: bool,
    pub problem: Option<BackupProblem>,
}

/// A backup that was opened to restore it.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BackupSummary {
    /// Unix seconds.
    pub created_at: i64,
    pub items: u32,
    /// Bytes to download.
    pub size: i64,
}

/// Handle to all vaults under one directory. Opaque to Dart.
#[frb(opaque)]
pub struct VaultApi {
    pub(crate) store: Arc<SharedStore>,
}

impl VaultApi {
    /// Opens the store under `root` (the app's private support directory).
    ///
    /// The store is also registered for biometric unlock, which reaches it
    /// from Kotlin over JNI (`crate::platform`), so the platform key never
    /// passes through Dart.
    pub fn open(root: String) -> Result<VaultApi, VaultError> {
        let mut store = VaultStore::open(PathBuf::from(root))?;
        if let Some(key) = crate::platform::device_key() {
            store.set_device_key(key);
        }
        let store = Arc::new(SharedStore::new(store));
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

    /// Creates a decoy for the open vault and returns its own 24 words. Show
    /// once, never store. Needs [`VaultApi::verify_passphrase`] first. Turns
    /// biometric unlock off for the open vault.
    pub fn create_decoy(&self, mut passphrase: Vec<u8>) -> Result<String, VaultError> {
        let result = self
            .write()
            .and_then(|mut s| Ok(s.create_decoy(&passphrase, KdfParams::MOBILE)?));
        passphrase.zeroize();
        Ok(result?.to_words().to_string())
    }

    /// Whether the open vault has a decoy. In the decoy this is false.
    pub fn has_decoy(&self) -> Result<bool, VaultError> {
        Ok(self.read()?.has_decoy()?)
    }

    /// Deletes the open vault's decoy, everything in it and its backup.
    pub fn remove_decoy(&self) -> Result<(), VaultError> {
        Ok(self.write()?.remove_decoy()?)
    }

    /// Makes a new recovery phrase for the open vault and returns its 24
    /// words. Show once, never store. The old phrase works until
    /// [`VaultApi::confirm_recovery_phrase`].
    pub fn renew_recovery_phrase(&self) -> Result<String, VaultError> {
        let phrase = self.write()?.renew_recovery_phrase()?;
        Ok(phrase.to_words().to_string())
    }

    /// Forgets that new phrase. The old one stays.
    pub fn cancel_recovery_phrase(&self) -> Result<(), VaultError> {
        Ok(self.write()?.cancel_recovery_phrase()?)
    }

    /// Whether the user confirmed writing down the open vault's current
    /// recovery phrase.
    pub fn recovery_phrase_confirmed(&self) -> Result<bool, VaultError> {
        Ok(self.read()?.recovery_phrase_confirmed()?)
    }

    /// Records that the user wrote down the recovery phrase. A new one from
    /// [`VaultApi::renew_recovery_phrase`] replaces the old one now.
    pub fn confirm_recovery_phrase(&self) -> Result<(), VaultError> {
        Ok(self.write()?.confirm_recovery_phrase()?)
    }

    /// Whether the in-vault camera notes where photos and videos were taken.
    /// Off unless the user turned it on.
    pub fn camera_keeps_location(&self) -> Result<bool, VaultError> {
        Ok(self.read()?.camera_keeps_location()?)
    }

    /// Changes that, for the open vault.
    pub fn set_camera_keeps_location(&self, keep: bool) -> Result<(), VaultError> {
        Ok(self.write()?.set_camera_keeps_location(keep)?)
    }

    /// What the open vault's documents may show while it is locked. Off
    /// unless the user turned it on.
    pub fn expiry_settings(&self) -> Result<ExpirySettings, VaultError> {
        Ok(self.read()?.expiry_settings()?.into())
    }

    /// Changes that. Fails with [`VaultError::InvalidInput`] if something is
    /// turned on while the vault has a decoy.
    pub fn set_expiry_settings(&self, settings: ExpirySettings) -> Result<(), VaultError> {
        Ok(self.write()?.set_expiry_settings(settings.into())?)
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
        self.read()
            .ok()
            .and_then(|s| s.current_vault())
            .map(|id| id.to_hex())
    }

    /// Removes the platform key slot.
    pub fn remove_platform_key(&self) -> Result<(), VaultError> {
        Ok(self.write()?.remove_platform_key()?)
    }

    /// Locks and zeroizes all keys, metadata and the search index. Running
    /// imports, exports and reads are stopped, not waited for.
    pub fn lock(&self) -> Result<(), VaultError> {
        self.store.lock();
        Ok(())
    }

    /// Whether a vault is unlocked. Cheap; runs on the calling isolate.
    #[frb(sync)]
    pub fn is_unlocked(&self) -> bool {
        self.read().map(|s| s.is_unlocked()).unwrap_or(false)
    }

    /// Imports a file the app can read by path (e.g. from a picker).
    pub fn import_file(
        &self,
        path: String,
        options: ImportOptions,
    ) -> Result<VaultItem, VaultError> {
        let session = self.store.session()?;
        let request = to_request(options)?;
        let input = std::io::BufReader::new(File::open(path)?);
        let id = self.store.import(session, input, request)?;
        Ok(to_item(&self.read()?.get(id)?))
    }

    /// Imports bytes already in memory (e.g. a camera capture or scan).
    pub fn import_bytes(
        &self,
        mut data: Vec<u8>,
        options: ImportOptions,
    ) -> Result<VaultItem, VaultError> {
        let request = to_request(options);
        let result = request.and_then(|request| {
            let session = self.store.session()?;
            let id = self.store.import(session, &data[..], request)?;
            Ok(to_item(&self.read()?.get(id)?))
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

    /// Prefix search over names, text on pages, and document types and
    /// holders.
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
        let result = parse_item(&id).and_then(|id| self.store.read_to(id, SinkWriter(&sink)));
        let _ = sink.add(ReadChunk {
            data: Vec::new(),
            error: result.err(),
            end: true,
        });
    }

    /// The start of an item's plaintext, for telling what a file is and for
    /// showing text. At most 4 MiB.
    pub fn read_start(&self, id: String, length: u32) -> Result<Vec<u8>, VaultError> {
        let id = parse_item(&id)?;
        let store = self.read()?;
        let size = store.get(id)?.size;
        let length = size.min(u64::from(length)).min(MAX_START);
        let mut start = Zeroizing::new(vec![0; length as usize]);
        let mut done = 0;
        while done < start.len() {
            match store.read_at(id, done as u64, &mut start[done..])? {
                0 => return Err(VaultError::WrongSecretOrCorrupted),
                n => done += n,
            }
        }
        Ok(std::mem::take(&mut *start))
    }

    /// The decrypted thumbnail (JPEG), if any.
    pub fn read_thumbnail(&self, id: String) -> Result<Option<Vec<u8>>, VaultError> {
        let thumb = self.read()?.read_thumbnail(parse_item(&id)?)?;
        Ok(thumb.map(|t| t.to_vec()))
    }

    /// Checks that an item reads back in full. Call before the user deletes
    /// the original it was imported from.
    pub fn verify(&self, id: String) -> Result<(), VaultError> {
        self.store.verify(parse_item(&id)?)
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

    /// Turns backup on for the open vault, or changes whether it waits for
    /// Wi-Fi. Kotlin does the uploading (`BackupWorker.kt`).
    pub fn enable_backup(&self, wifi_only: bool) -> Result<(), VaultError> {
        Ok(self.write()?.enable_backup(wifi_only)?)
    }

    /// Turns it off. The next background run deletes what is stored.
    pub fn disable_backup(&self) -> Result<(), VaultError> {
        Ok(self.write()?.disable_backup()?)
    }

    /// The open vault's backup, or `None` if it is off.
    pub fn backup_status(&self) -> Result<Option<BackupStatus>, VaultError> {
        Ok(self.read()?.backup_status()?.map(|s| BackupStatus {
            wifi_only: s.wifi_only,
            passphrase_opens: s.passphrase_opens,
            last_backup: s.last_backup,
            last_checked: s.last_checked,
            size: to_i64(s.size),
            pending: s.pending,
            deleting: s.deleting,
            problem: s.problem.map(Into::into),
        }))
    }

    /// Lets the PIN, pattern or passphrase open the backup too. Needs the
    /// current one, which is zeroized here.
    pub fn allow_backup_passphrase(&self, mut passphrase: Vec<u8>) -> Result<(), VaultError> {
        let result = self
            .write()
            .and_then(|mut s| Ok(s.allow_backup_passphrase(&passphrase)?));
        passphrase.zeroize();
        result
    }

    /// Turns that off.
    pub fn forbid_backup_passphrase(&self) -> Result<(), VaultError> {
        Ok(self.write()?.forbid_backup_passphrase()?)
    }

    /// Seals what the next backup uploads, if the vault changed. Locking
    /// does this too.
    pub fn prepare_backup(&self) -> Result<(), VaultError> {
        Ok(self.write()?.prepare_backup()?)
    }

    /// Lets this phone replace what another phone backed up.
    pub fn take_over_backup(&self) -> Result<(), VaultError> {
        Ok(self.write()?.take_over_backup()?)
    }

    /// Forgets a [`BackupProblem::RolledBack`] warning.
    pub fn dismiss_backup_warning(&self) -> Result<(), VaultError> {
        Ok(self.write()?.dismiss_backup_warning()?)
    }

    /// Second step of a restore, once Kotlin has fetched the backups: finds
    /// the one this PIN, pattern or passphrase opens.
    pub fn open_backup(&self, mut passphrase: Vec<u8>) -> Result<BackupSummary, VaultError> {
        let result = self.open_backup_with(RestoreSecret::Passphrase(&passphrase));
        passphrase.zeroize();
        result
    }

    /// Same with the 24-word recovery phrase.
    pub fn open_backup_with_recovery_phrase(
        &self,
        mut words: String,
    ) -> Result<BackupSummary, VaultError> {
        let phrase = RecoveryPhrase::parse(&words);
        words.zeroize();
        self.open_backup_with(RestoreSecret::Recovery(&phrase?))
    }

    /// Last step of a restore, once Kotlin has downloaded it: puts the vault
    /// in place, opens it and returns its id. Fails if items are damaged,
    /// unless `without_damaged` leaves them out.
    pub fn finish_restore(
        &self,
        without_damaged: bool,
        wifi_only: bool,
    ) -> Result<String, VaultError> {
        let opened = self.store.take_restore()?;
        Ok(self
            .write()?
            .finish_restore(opened, without_damaged, wifi_only)?
            .to_hex())
    }

    /// Stops a restore and drops its key. What was downloaded stays, as
    /// ciphertext, so that the next attempt continues there.
    #[frb(sync)]
    pub fn cancel_restore(&self) {
        self.store.cancel_restore();
    }

    fn open_backup_with(&self, secret: RestoreSecret<'_>) -> Result<BackupSummary, VaultError> {
        let opened = self.read()?.open_backup(secret)?;
        let summary = opened.summary();
        self.store.start_restore(opened);
        Ok(BackupSummary {
            created_at: summary.created_at,
            items: u32::try_from(summary.items).unwrap_or(u32::MAX),
            size: to_i64(summary.size),
        })
    }

    fn read(&self) -> Result<RwLockReadGuard<'_, VaultStore>, VaultError> {
        self.store.read()
    }

    fn write(&self) -> Result<RwLockWriteGuard<'_, VaultStore>, VaultError> {
        self.store.write()
    }
}

/// One event of [`VaultApi::read_stream`].
#[derive(Clone)]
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

pub(crate) fn parse_item(id: &str) -> Result<ItemId, VaultError> {
    ItemId::from_hex(id).map_err(|_| VaultError::InvalidInput)
}

pub(crate) fn parse_album(id: &str) -> Result<AlbumId, VaultError> {
    AlbumId::from_hex(id).map_err(|_| VaultError::InvalidInput)
}

fn to_request(o: ImportOptions) -> Result<ImportRequest, VaultError> {
    let mut request = ImportRequest::new(o.name, o.kind.into(), o.created_at);
    request.album = o.album_id.as_deref().map(parse_album).transpose()?;
    request.ocr_text = o.ocr_text;
    request.thumbnail = o.thumbnail;
    Ok(request)
}

fn to_i64(size: u64) -> i64 {
    i64::try_from(size).unwrap_or(i64::MAX)
}

pub(crate) fn to_item(m: &ItemMeta) -> VaultItem {
    VaultItem {
        id: m.id.to_hex(),
        kind: m.item_type.into(),
        name: m.name.clone(),
        album_id: m.album.map(|a| a.to_hex()),
        created_at: m.created_at,
        size: to_i64(m.size),
        has_thumbnail: m.thumbnail_blob.is_some(),
        document: m.document.as_ref().map(|d| DocumentInfo {
            doc_type: d.doc_type.clone(),
            holder: d.holder.clone(),
            expiry_date: d.expiry_date,
            masked_number: d.masked_number.clone(),
            page_count: m.pages.len() as u32,
            unread_pages: m.pages.iter().filter(|p| p.is_unread()).count() as u32,
            unchecked: d.unchecked,
        }),
        ocr_text: m.ocr_text.clone(),
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn debug_output_says_nothing() {
        let created = CreatedVault {
            vault_id: "id".into(),
            recovery_words: "abandon".into(),
        };
        assert!(format!("{created:?}") == "CreatedVault([REDACTED])");
        let album = VaultAlbum {
            id: "id".into(),
            name: "Hospital".into(),
            created_at: 0,
        };
        assert!(format!("{:?}", Some(album)) == "Some(VaultAlbum([REDACTED]))");
    }
}
