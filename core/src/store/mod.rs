//! Vault storage: several independent vaults in one install, each a
//! directory of opaque, randomly named ciphertext files.
//!
//! ```text
//! <root>/attempts                            wrong-passphrase counter
//! <root>/vaults/<vault id>/header            key slots (VaultHeader v1)
//! <root>/vaults/<vault id>/records/<id>      one sealed metadata record per item or album
//! <root>/vaults/<vault id>/blobs/<blob id>   content and thumbnails, chunked file format v1
//! <root>/vaults/<vault id>/backup/           only if backup is on (see [`crate::backup`])
//! ```
//!
//! No names, extensions or dates appear on disk; every file's modification
//! time is set to a fixed value. All vaults look alike, and
//! [`VaultStore::unlock`] tries the passphrase against every vault without
//! stopping early, so a decoy vault and a real vault share one unlock
//! screen and unlock time does not reveal which one opened.
//!
//! Sizes are padded (see [`padding`]), so they say little about the content.
//!
//! While a vault is unlocked, its master key, metadata and search index
//! are held in memory; [`VaultStore::lock`] drops and zeroizes all of them.

mod attempts;
mod backup;
mod decoy;
pub(crate) mod fsutil;
pub mod model;
pub(crate) mod padding;
mod search;
mod thumbnail;

use std::collections::HashMap;
use std::fs::{self, File};
use std::io::{BufReader, BufWriter, Cursor, Read, Write};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex, OnceLock, PoisonError};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use zeroize::{Zeroize, Zeroizing};

use crate::aead;
use crate::backup::files::BackupDir;
use crate::device_key::{self, DeviceKey, DeviceKeyError};
use crate::error::{CoreError, Result};
use crate::file::{decrypt_bytes, decrypt_file, encrypt_file, ChunkReader};
use crate::kdf::KdfParams;
use crate::keys::{MasterKey, PlatformKey};
use crate::recovery::RecoveryPhrase;
use crate::vault::VaultHeader;

pub use model::{
    mask_number, Album, AlbumId, BlobId, DateField, DateQuestion, DocumentFields, ExpirySettings,
    ExpiryWidget, ImportRequest, ItemId, ItemMeta, ItemType, LineBox, ListFilter, PageMeta,
    PageText, Recognition, VaultId, UNNAMED_DOCUMENT,
};
pub use thumbnail::THUMBNAIL_MAX_SIDE;

use attempts::Attempts;
use model::{Record, RecordFile, VaultSettings, RECORD_VERSION};
use padding::{pad_json, padded_record_len, Padded, Unpadded};
use search::SearchIndex;

pub(crate) const VAULTS_DIR: &str = "vaults";
const ATTEMPTS_FILE: &str = "attempts";
const HEADER_FILE: &str = "header";
const RECORDS_DIR: &str = "records";
pub(crate) const BLOBS_DIR: &str = "blobs";
const LABEL_RECORD: &[u8] = b"vaultnest/v1/record";
/// Photos up to this size are held in memory at import to make a thumbnail.
/// Larger ones are streamed and get no generated thumbnail.
const MAX_PHOTO_IN_MEMORY: u64 = 64 * 1024 * 1024;
/// With several vaults, loading the one that was unlocked takes at least this
/// long. Otherwise a nearly empty decoy would open faster than a full vault.
const MIN_LOAD_TIME: Duration = Duration::from_millis(500);

/// Result of [`VaultStore::create_vault`].
#[derive(Debug)]
pub struct CreatedVault {
    /// The new vault's id.
    pub vault_id: VaultId,
    /// Show to the user once; it is not stored.
    pub recovery_phrase: RecoveryPhrase,
}

/// Entry point to all vaults under one root directory (the app's private
/// storage). At most one vault is unlocked at a time.
pub struct VaultStore {
    root: PathBuf,
    session: Option<Session>,
    device_key: Option<Arc<dyn DeviceKey>>,
    attempts: Attempts,
    failed_before_unlock: u32,
    /// Number of sessions opened so far.
    sessions: u64,
}

impl core::fmt::Debug for VaultStore {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.debug_struct("VaultStore")
            .field("unlocked", &self.session.is_some())
            .finish_non_exhaustive()
    }
}

/// State of the unlocked vault. Dropping it zeroizes the master key, every
/// metadata record and the search index.
struct Session {
    vault_id: VaultId,
    dir: PathBuf,
    header: VaultHeader,
    master_key: MasterKey,
    items: HashMap<ItemId, ItemMeta>,
    albums: HashMap<AlbumId, Album>,
    /// Built by the first search: doing it at unlock would make a vault with
    /// a lot of OCR text open noticeably slower than a nearly empty decoy.
    index: OnceLock<SearchIndex>,
    settings: VaultSettings,
    skipped_records: usize,
    /// Whether the passphrase may be changed: the user just proved they know
    /// the current one, or the recovery phrase.
    change_allowed: bool,
    /// Whether this is the setup of a new vault: the user just entered its
    /// passphrase, and has not confirmed the recovery phrase before.
    in_setup: bool,
    /// A new recovery phrase that the user is writing down. It opens nothing
    /// until [`VaultStore::confirm_recovery_phrase`].
    new_recovery: Option<RecoveryPhrase>,
    /// Passphrase changes and decoys made since unlock, and when the last one was.
    changes: u32,
    last_change: i64,
    /// Tells this session apart from any other, including a later one of the
    /// same vault.
    serial: u64,
    /// The item being played (see [`VaultStore::read_at`]).
    reader: Mutex<Option<(BlobId, ChunkReader<File>)>>,
}

/// An item encrypted by [`VaultStore::prepare_import`] but not yet in the
/// vault. Dropping it uncommitted deletes its files.
#[derive(Debug)]
pub struct PreparedImport {
    session: u64,
    meta: ItemMeta,
    blobs: PendingBlobs,
}

/// Blob files that no record refers to yet. Deleted on drop unless kept.
#[derive(Debug, Default)]
struct PendingBlobs(Vec<PathBuf>);

impl PendingBlobs {
    fn keep(mut self) {
        self.0.clear();
    }
}

impl Drop for PendingBlobs {
    fn drop(&mut self) {
        for path in &self.0 {
            // Best effort: what is left is removed at the next unlock.
            let _ = fsutil::secure_delete(path);
        }
    }
}

impl VaultStore {
    /// Opens (creating if needed) the store under `root`. No vault is
    /// unlocked.
    pub fn open(root: impl Into<PathBuf>) -> Result<Self> {
        let root = root.into();
        fs::create_dir_all(root.join(VAULTS_DIR))?;
        let attempts = Attempts::load(root.join(ATTEMPTS_FILE));
        Ok(Self {
            root,
            session: None,
            device_key: None,
            attempts,
            failed_before_unlock: 0,
            sessions: 0,
        })
    }

    /// Gives the store the key of this device's secure hardware. New
    /// passphrases then work only together with it, and existing vaults are
    /// changed over when they are next opened with their passphrase.
    pub fn set_device_key(&mut self, key: Arc<dyn DeviceKey>) {
        self.device_key = Some(key);
    }

    /// Creates a new, locked vault. Fails with
    /// [`CoreError::PassphraseInUse`] if the passphrase already opens
    /// another vault here, since one of the two would become unreachable.
    pub fn create_vault(&mut self, passphrase: &[u8], params: KdfParams) -> Result<CreatedVault> {
        if passphrase.is_empty() {
            return Err(CoreError::EmptyPassphrase);
        }
        params.validate()?;
        self.check_passphrase_unused(passphrase, None)?;
        // Starting afresh instead of finishing a restore.
        self.discard_restore();
        // The recovery phrase starts unconfirmed.
        self.write_new_vault(VaultId::random(), passphrase, params, false)
    }

    fn write_new_vault(
        &self,
        vault_id: VaultId,
        passphrase: &[u8],
        params: KdfParams,
        recovery_confirmed: bool,
    ) -> Result<CreatedVault> {
        let created = {
            let device = device_key::usable(self.device_key.as_deref());
            VaultHeader::create(passphrase, params, device)?
        };
        let dir = self.vault_dir(vault_id);
        fs::create_dir(&dir)?;
        fs::create_dir(dir.join(RECORDS_DIR))?;
        fs::create_dir(dir.join(BLOBS_DIR))?;
        // The header goes last: the vault only exists once it is there.
        let session = Session::empty(
            vault_id,
            dir,
            created.header,
            created.master_key,
            recovery_confirmed,
        );
        session.write_settings()?;
        session.write_header(&session.header)?;
        Ok(CreatedVault {
            vault_id,
            recovery_phrase: created.recovery_phrase,
        })
    }

    /// Number of vaults in this install. Not secret: the directories are
    /// visible on disk.
    pub fn vault_count(&self) -> Result<usize> {
        Ok(self.vault_headers()?.len())
    }

    /// Unlocks whichever vault `passphrase` opens, locking any open vault
    /// first. Every vault is tried, with no early exit. Fails with
    /// [`CoreError::Decrypt`] if none matches.
    ///
    /// After several wrong passphrases in a row it fails with
    /// [`CoreError::TooManyAttempts`], without trying the passphrase, until
    /// [`VaultStore::unlock_delay`] has passed.
    pub fn unlock(&mut self, passphrase: &[u8]) -> Result<VaultId> {
        self.unlock_at(passphrase, now())
    }

    fn unlock_at(&mut self, passphrase: &[u8], now: i64) -> Result<VaultId> {
        if passphrase.is_empty() {
            return Err(CoreError::EmptyPassphrase);
        }
        self.lock();
        self.attempts.reanchor(now);
        if self.attempts.wait(now) > 0 {
            return Err(CoreError::TooManyAttempts);
        }
        let (failures, last_failure) = self.attempts.snapshot();
        self.attempts.record_failure(now);
        let device = self.device_key.clone();
        let device = device.as_deref();
        let result = self.unlock_by(|h| h.unlock_with_passphrase(passphrase, device));
        match result {
            // This attempt was right, so it is not one of the failures.
            Ok(_) => {
                self.failed_before_unlock = failures;
                let session = self.session_mut()?;
                session.in_setup = !session.settings.recovery_confirmed;
                // Best effort: the vault opens as before, and the next unlock
                // tries again.
                let _ = session.bind_passphrase(passphrase, device);
            }
            // Counted without the device key too: a vault that doesn't need
            // it was tried.
            Err(CoreError::Decrypt | CoreError::DeviceKey(_)) => {}
            Err(_) => self.attempts.restore(failures, last_failure),
        }
        result
    }

    /// Seconds until [`VaultStore::unlock`] (or, while a vault is open,
    /// [`VaultStore::verify_passphrase`]) accepts another passphrase; 0 if
    /// it does now. The recovery phrase and platform key are never delayed:
    /// neither can be guessed.
    pub fn unlock_delay(&self) -> u32 {
        self.wait_at(now())
    }

    fn wait_at(&self, now: i64) -> u32 {
        let after_changes = self
            .session
            .as_ref()
            .map_or(0, |s| attempts::remaining(s.changes, s.last_change, now));
        self.attempts.wait(now).max(after_changes)
    }

    /// Checks the open vault's current passphrase, which allows one
    /// [`VaultStore::change_passphrase`]. Without this, someone who picks up
    /// an unlocked phone could replace the passphrase.
    ///
    /// Wrong ones count as failed attempts and cause the same delays as in
    /// [`VaultStore::unlock`]; the vault stays open. Only the open vault is
    /// tried, so another vault's passphrase is simply wrong.
    pub fn verify_passphrase(&mut self, passphrase: &[u8]) -> Result<()> {
        self.verify_passphrase_at(passphrase, now())
    }

    fn verify_passphrase_at(&mut self, passphrase: &[u8], now: i64) -> Result<()> {
        if passphrase.is_empty() {
            return Err(CoreError::EmptyPassphrase);
        }
        self.session_mut()?.change_allowed = false;
        self.attempts.reanchor(now);
        if self.wait_at(now) > 0 {
            return Err(CoreError::TooManyAttempts);
        }
        let (failures, last_failure) = self.attempts.snapshot();
        self.attempts.record_failure(now);
        let device = self.device_key.clone();
        let device = device.as_deref();
        let result = self
            .session()?
            .header
            .unlock_with_passphrase(passphrase, device);
        match result {
            Ok(_) => {
                self.attempts.clear();
                let session = self.session_mut()?;
                session.change_allowed = true;
                // For who always unlocks another way. Best effort, as there.
                let _ = session.bind_passphrase(passphrase, device);
                Ok(())
            }
            Err(CoreError::Decrypt) => Err(CoreError::Decrypt),
            Err(e) => {
                self.attempts.restore(failures, last_failure);
                Err(e)
            }
        }
    }

    /// Wrong passphrases entered between the previous unlock and the current
    /// one, to show to the user (threat model R12). 0 while locked.
    pub fn failed_attempts_before_unlock(&self) -> u32 {
        self.failed_before_unlock
    }

    /// Replaces the unlocked vault's passphrase. Allowed once after
    /// [`VaultStore::verify_passphrase`] or an unlock with the recovery
    /// phrase; otherwise fails with [`CoreError::NotVerified`].
    ///
    /// Fails with [`CoreError::PassphraseInUse`] if the new one opens another
    /// vault. That lets someone inside one vault test guesses at another's
    /// passphrase, so repeated changes cause the same delays as wrong
    /// passphrases.
    pub fn change_passphrase(&mut self, new_passphrase: &[u8], params: KdfParams) -> Result<()> {
        if new_passphrase.is_empty() {
            return Err(CoreError::EmptyPassphrase);
        }
        params.validate()?;
        let session = self.session()?;
        if !session.change_allowed {
            return Err(CoreError::NotVerified);
        }
        self.check_passphrase_unused(new_passphrase, Some(session.vault_id))?;
        let device = self.device_key.clone();
        let device = device_key::usable(device.as_deref());
        let session = self.session_mut()?;
        let mut header = session.header.clone();
        header.change_passphrase(&session.master_key, new_passphrase, params, device)?;
        // Settings first: if we stop in between, the backup opens with the
        // new passphrase and not with one the user gave up.
        let previous = session.settings.backup_slot.clone();
        if session.settings.backup_passphrase {
            let slot = header.portable_slot(&session.master_key, new_passphrase)?;
            session.change_settings(|s| s.backup_slot = Some(slot))?;
        }
        if let Err(e) = session.write_header(&header) {
            if session.settings.backup_passphrase {
                let _ = session.change_settings(|s| s.backup_slot = previous);
            }
            return Err(e);
        }
        session.header = header;
        session.spend_change();
        Ok(())
    }

    /// Makes a new recovery phrase for the unlocked vault, to show once. It
    /// replaces the old one in [`VaultStore::confirm_recovery_phrase`], when
    /// the user has written it down. Until then only the old one works, so
    /// stopping halfway (a lock, a crash) changes nothing.
    ///
    /// Allowed while the current one is unconfirmed, and once after
    /// [`VaultStore::verify_passphrase`]; otherwise fails with
    /// [`CoreError::NotVerified`]. A new phrase is a new way in, so having
    /// the vault open is not enough.
    pub fn renew_recovery_phrase(&mut self) -> Result<RecoveryPhrase> {
        let s = self.session_mut()?;
        if s.settings.recovery_confirmed && !s.change_allowed {
            return Err(CoreError::NotVerified);
        }
        s.change_allowed = false;
        let phrase = RecoveryPhrase::generate()?;
        s.new_recovery = Some(phrase.duplicate());
        Ok(phrase)
    }

    /// Forgets the phrase from [`VaultStore::renew_recovery_phrase`]. The old
    /// one stays.
    pub fn cancel_recovery_phrase(&mut self) -> Result<()> {
        self.session_mut()?.new_recovery = None;
        Ok(())
    }

    /// Whether the user confirmed writing down the current recovery phrase.
    pub fn recovery_phrase_confirmed(&self) -> Result<bool> {
        Ok(self.session()?.settings.recovery_confirmed)
    }

    /// Records that the user wrote down the recovery phrase. If that is a new
    /// one from [`VaultStore::renew_recovery_phrase`], it replaces the old
    /// one now, which stops working.
    ///
    /// On an error it can be called again.
    pub fn confirm_recovery_phrase(&mut self) -> Result<()> {
        let s = self.session_mut()?;
        if let Some(phrase) = s.new_recovery.take() {
            // The header is replaced in one step, so one of the two phrases
            // always works.
            let replaced = s.update_header(|h, mk| h.set_recovery_phrase(mk, &phrase));
            if replaced.is_err() {
                s.new_recovery = Some(phrase);
                return replaced;
            }
        }
        s.change_settings(|s| s.recovery_confirmed = true)
    }

    /// Whether the in-vault camera notes where photos and videos were taken.
    /// Off unless the user turned it on.
    pub fn camera_keeps_location(&self) -> Result<bool> {
        Ok(self.session()?.settings.camera_keeps_location)
    }

    /// Changes that.
    pub fn set_camera_keeps_location(&mut self, keep: bool) -> Result<()> {
        self.session_mut()?
            .change_settings(|s| s.camera_keeps_location = keep)
    }

    /// What the open vault's documents may show while it is locked. Off unless
    /// the user turned it on.
    pub fn expiry_settings(&self) -> Result<ExpirySettings> {
        Ok(self.session()?.settings.expiry.clone())
    }

    /// Changes that. Fails with [`CoreError::InvalidInput`] if the days make
    /// no sense, or if something is turned on while the vault has a decoy (see
    /// [`VaultStore::create_decoy`]).
    pub fn set_expiry_settings(&mut self, mut settings: ExpirySettings) -> Result<()> {
        settings.tidy()?;
        if settings.is_on() && self.has_decoy()? {
            return Err(CoreError::InvalidInput);
        }
        self.session_mut()?.change_settings(|s| s.expiry = settings)
    }

    /// Unlocks with a recovery phrase.
    pub fn unlock_with_recovery_phrase(&mut self, phrase: &RecoveryPhrase) -> Result<VaultId> {
        let vault_id = self.unlock_by(|h| h.unlock_with_recovery_phrase(phrase))?;
        // The user may have forgotten the passphrase and needs a new one.
        self.session_mut()?.change_allowed = true;
        Ok(vault_id)
    }

    /// Unlocks with a platform key from the app (after biometrics).
    pub fn unlock_with_platform_key(&mut self, key: &PlatformKey) -> Result<VaultId> {
        self.unlock_by(|h| h.unlock_with_platform_key(key))
    }

    /// Locks: drops and zeroizes the master key, all metadata and the
    /// search index. Safe to call when already locked.
    ///
    /// If backup is on and something changed, the sealed metadata for it is
    /// written first, because that needs the key.
    pub fn lock(&mut self) {
        if let Some(session) = self.session.take() {
            // Best effort: locking matters more. The next lock tries again.
            let _ = session.prepare_backup();
        }
        self.failed_before_unlock = 0;
    }

    /// Whether a vault is unlocked.
    pub fn is_unlocked(&self) -> bool {
        self.session.is_some()
    }

    /// The unlocked vault's id.
    pub fn current_vault(&self) -> Option<VaultId> {
        self.session.as_ref().map(|s| s.vault_id)
    }

    /// Number of records that failed to decrypt at unlock (corrupted or
    /// tampered). They are left on disk untouched.
    pub fn skipped_records(&self) -> Result<usize> {
        Ok(self.session()?.skipped_records)
    }

    /// Enrols a platform key for the unlocked vault. Fails with
    /// [`CoreError::InvalidInput`] if it has a decoy (see
    /// [`VaultStore::create_decoy`]).
    ///
    /// Allowed once after [`VaultStore::verify_passphrase`], and once while a
    /// new vault is being set up; otherwise fails with
    /// [`CoreError::NotVerified`]. Without this, someone whose finger is
    /// enrolled on the phone could pick it up unlocked and give themselves
    /// lasting access.
    pub fn enroll_platform_key(&mut self, key: &PlatformKey) -> Result<()> {
        if self.has_decoy()? {
            return Err(CoreError::InvalidInput);
        }
        let session = self.session_mut()?;
        if !session.change_allowed && !session.in_setup {
            return Err(CoreError::NotVerified);
        }
        session.update_header(|header, mk| header.set_platform_key(mk, key))?;
        session.change_allowed = false;
        session.in_setup = false;
        Ok(())
    }

    /// Whether the unlocked vault has a platform key slot. Only the open
    /// vault is reported, so a decoy never reveals another vault's settings.
    pub fn has_platform_key(&self) -> Result<bool> {
        Ok(self.session()?.header.has_platform_key())
    }

    /// Removes the platform key slot of the unlocked vault.
    pub fn remove_platform_key(&mut self) -> Result<()> {
        self.session_mut()?.update_header(|header, _| {
            header.remove_platform_key();
            Ok(())
        })
    }

    /// Encrypts `input` into the vault as a new item and returns its id.
    /// Makes an encrypted thumbnail when possible (see [`ImportRequest`]).
    pub fn import<R: Read>(&mut self, input: R, mut request: ImportRequest) -> Result<ItemId> {
        let prepared = self.session()?.prepare_import(input, &mut request)?;
        self.commit_import(prepared)
    }

    /// First half of [`VaultStore::import`], and the slow one: encrypts
    /// `input` and its thumbnail to disk. Needs only shared access, so the
    /// vault can be read meanwhile. Finish with
    /// [`VaultStore::commit_import`].
    pub fn prepare_import<R: Read>(
        &self,
        input: R,
        mut request: ImportRequest,
    ) -> Result<PreparedImport> {
        self.session()?.prepare_import(input, &mut request)
    }

    /// Adds a prepared item to the vault and returns its id. Fails with
    /// [`CoreError::Locked`] if the vault was locked since it was prepared,
    /// even if it is open again.
    pub fn commit_import(&mut self, prepared: PreparedImport) -> Result<ItemId> {
        let PreparedImport {
            session,
            meta,
            blobs,
        } = prepared;
        let s = self.session_mut()?;
        if s.serial != session {
            return Err(CoreError::Locked);
        }
        if meta.album.is_some_and(|a| !s.albums.contains_key(&a)) {
            return Err(CoreError::NotFound);
        }
        let id = meta.id;
        s.save_item(meta)?;
        blobs.keep();
        Ok(id)
    }

    /// Streams an item's plaintext to `output`. On error, discard what was
    /// written (see [`decrypt_file`]).
    pub fn read_stream<W: Write>(&self, id: ItemId, output: W) -> Result<u64> {
        let s = self.session()?;
        let meta = s.items.get(&id).ok_or(CoreError::NotFound)?;
        let file = File::open(s.blob_path(meta.content_blob))?;
        let mut output = Unpadded::new(output, meta.size);
        decrypt_file(
            &s.master_key,
            &s.blob_file_id(meta.content_blob),
            BufReader::new(file),
            &mut output,
        )?;
        if !output.is_complete() {
            return Err(CoreError::Decrypt);
        }
        Ok(meta.size)
    }

    /// Reads part of an item's plaintext, starting at `offset`, for video
    /// players that seek. Returns the number of bytes copied; fewer than
    /// `buf.len()` only at the end. On error, discard what is in `buf`.
    ///
    /// The item last read stays open until another is read, it is deleted or
    /// the vault locks.
    pub fn read_at(&self, id: ItemId, offset: u64, buf: &mut [u8]) -> Result<usize> {
        let s = self.session()?;
        let meta = s.items.get(&id).ok_or(CoreError::NotFound)?;
        let blob = meta.content_blob;
        // Not into the padding.
        let left = meta.size.saturating_sub(offset).min(buf.len() as u64);
        let buf = &mut buf[..left as usize];
        let mut open = s.reader.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some((current, reader)) = open.as_mut() {
            if *current == blob {
                return reader.read_at(offset, buf);
            }
        }
        *open = None;
        let file = File::open(s.blob_path(blob))?;
        let reader = ChunkReader::open(&s.master_key, &s.blob_file_id(blob), file)?;
        open.insert((blob, reader)).1.read_at(offset, buf)
    }

    /// Checks that an item can be read back in full: every byte decrypts and
    /// the size is what was imported. Call before the user deletes the
    /// original. The plaintext goes to `output`, normally
    /// [`std::io::sink`]; one that fails stops the check early.
    pub fn verify<W: Write>(&self, id: ItemId, output: W) -> Result<()> {
        self.read_stream(id, output).map(|_| ())
    }

    /// The decrypted thumbnail (JPEG), if the item has one.
    pub fn read_thumbnail(&self, id: ItemId) -> Result<Option<Zeroizing<Vec<u8>>>> {
        let s = self.session()?;
        let meta = s.items.get(&id).ok_or(CoreError::NotFound)?;
        match meta.thumbnail_blob {
            None => Ok(None),
            Some(blob) => s.read_blob(blob, meta.thumbnail_size).map(Some),
        }
    }

    /// The decrypted picture (JPEG) of a document's page, counted from 0.
    pub fn read_page(&self, id: ItemId, page: usize) -> Result<Zeroizing<Vec<u8>>> {
        let s = self.session()?;
        let meta = s.items.get(&id).ok_or(CoreError::NotFound)?;
        let page = meta.pages.get(page).ok_or(CoreError::NotFound)?;
        s.read_blob(page.blob, Some(page.size))
    }

    /// The next page whose text hasn't been read yet, newest document first.
    pub fn next_unread_page(&self) -> Result<Option<(ItemId, usize)>> {
        let s = self.session()?;
        let unread = |m: &ItemMeta| m.pages.iter().position(PageMeta::is_unread);
        Ok(s.items
            .values()
            .filter_map(|m| Some((m.created_at, m.id, unread(m)?)))
            .max_by_key(|(created_at, id, _)| (*created_at, *id))
            .map(|(_, id, page)| (id, page)))
    }

    /// Stores the text recognised on a page, which makes it searchable. An
    /// empty one means that there is none.
    ///
    /// With a document's last page comes what was `recognised` about it. That
    /// only fills in what is empty, and it is stored together with the text,
    /// so that it can't get lost in between.
    pub fn set_page_text(
        &mut self,
        id: ItemId,
        page: usize,
        text: PageText,
        recognised: Option<&Recognition>,
    ) -> Result<()> {
        let s = self.session_mut()?;
        let mut meta = s.items.get(&id).cloned().ok_or(CoreError::NotFound)?;
        let target = meta.pages.get_mut(page).ok_or(CoreError::NotFound)?;
        target.text.zeroize();
        target.text = Some(text.text.clone());
        target.boxes = Some(text.boxes.clone());
        if let Some(recognised) = recognised {
            meta.recognise(recognised);
        }
        s.save_item(meta)
    }

    /// Changes a document's name and fields. The masked number follows from
    /// the number. Fails with [`CoreError::InvalidInput`] if the item isn't a
    /// document or the name is empty.
    pub fn update_document(
        &mut self,
        id: ItemId,
        name: &str,
        mut fields: DocumentFields,
    ) -> Result<()> {
        let s = self.session_mut()?;
        let mut meta = s.items.get(&id).cloned().ok_or(CoreError::NotFound)?;
        if meta.item_type != ItemType::Document {
            return Err(CoreError::InvalidInput);
        }
        meta.name.zeroize();
        meta.name = valid_name(name)?;
        fields.tidy();
        meta.document = Some(fields);
        s.save_item(meta)
    }

    /// Gives an item a thumbnail made from `source` (JPEG or PNG), in place
    /// of the one it has. For a recorded video, whose first picture can only
    /// be decoded once it is in the vault. Fails with
    /// [`CoreError::InvalidInput`] if `source` can't be decoded.
    pub fn set_thumbnail(&mut self, id: ItemId, source: &[u8]) -> Result<()> {
        let s = self.session_mut()?;
        let mut meta = s.items.get(&id).cloned().ok_or(CoreError::NotFound)?;
        let thumbnail = thumbnail::make_thumbnail(source).ok_or(CoreError::InvalidInput)?;
        let blob = BlobId::random();
        let pending = PendingBlobs(vec![s.blob_path(blob)]);
        meta.thumbnail_size = Some(s.write_blob(blob, &thumbnail[..])?);
        let old = meta.thumbnail_blob.replace(blob);
        s.save_item(meta)?;
        pending.keep();
        if let Some(old) = old {
            fsutil::secure_delete(&s.blob_path(old))?;
        }
        Ok(())
    }

    /// One item's metadata.
    pub fn get(&self, id: ItemId) -> Result<ItemMeta> {
        self.session()?
            .items
            .get(&id)
            .cloned()
            .ok_or(CoreError::NotFound)
    }

    /// Items matching `filter`, newest first.
    pub fn list(&self, filter: ListFilter) -> Result<Vec<ItemMeta>> {
        let s = self.session()?;
        let items = s.items.values().filter(|m| {
            filter.album.is_none_or(|a| m.album == Some(a))
                && filter.item_type.is_none_or(|t| m.item_type == t)
        });
        Ok(sorted(items))
    }

    /// Items whose name, OCR text or document type match every word of
    /// `query` by prefix, newest first. Uses the in-memory index only; no
    /// file content is decrypted.
    pub fn search(&self, query: &str) -> Result<Vec<ItemMeta>> {
        let s = self.session()?;
        let index = s.index.get_or_init(|| SearchIndex::new(s.items.values()));
        let ids = index.search(query);
        Ok(sorted(ids.iter().filter_map(|id| s.items.get(id))))
    }

    /// Deletes an item: its record, content and thumbnail are overwritten
    /// with random bytes where the platform allows, then removed.
    pub fn delete(&mut self, id: ItemId) -> Result<()> {
        let s = self.session_mut()?;
        let meta = s.items.get(&id).cloned().ok_or(CoreError::NotFound)?;
        s.mark_changed()?;
        // Record first: if we crash after this, the blobs are orphans and
        // are removed at the next unlock.
        fsutil::secure_delete(&s.record_path(id.as_bytes()))?;
        s.items.remove(&id);
        if let Some(index) = s.index.get_mut() {
            index.remove(&meta);
        }
        *s.reader.get_mut().unwrap_or_else(PoisonError::into_inner) = None;
        for blob in meta.blobs() {
            fsutil::secure_delete(&s.blob_path(blob))?;
        }
        Ok(())
    }

    /// Moves an item into an album, or out of any album with `None`.
    pub fn set_item_album(&mut self, id: ItemId, album: Option<AlbumId>) -> Result<()> {
        let s = self.session_mut()?;
        if let Some(a) = album {
            if !s.albums.contains_key(&a) {
                return Err(CoreError::NotFound);
            }
        }
        let mut meta = s.items.get(&id).cloned().ok_or(CoreError::NotFound)?;
        meta.album = album;
        s.save_item(meta)
    }

    /// Creates an album.
    pub fn create_album(&mut self, name: &str) -> Result<AlbumId> {
        let s = self.session_mut()?;
        let album = Album {
            id: AlbumId::random(),
            name: valid_name(name)?,
            created_at: now(),
        };
        let id = album.id;
        s.save_album(album)?;
        Ok(id)
    }

    /// Renames an album.
    pub fn rename_album(&mut self, id: AlbumId, name: &str) -> Result<()> {
        let s = self.session_mut()?;
        let mut album = s.albums.get(&id).cloned().ok_or(CoreError::NotFound)?;
        album.name = valid_name(name)?;
        s.save_album(album)
    }

    /// Deletes an album. Its items stay in the vault, outside any album.
    pub fn delete_album(&mut self, id: AlbumId) -> Result<()> {
        let s = self.session_mut()?;
        if !s.albums.contains_key(&id) {
            return Err(CoreError::NotFound);
        }
        let members: Vec<ItemMeta> = s
            .items
            .values()
            .filter(|m| m.album == Some(id))
            .cloned()
            .collect();
        for mut meta in members {
            meta.album = None;
            s.save_item(meta)?;
        }
        s.mark_changed()?;
        fsutil::secure_delete(&s.record_path(id.as_bytes()))?;
        s.albums.remove(&id);
        Ok(())
    }

    /// All albums, oldest first.
    pub fn list_albums(&self) -> Result<Vec<Album>> {
        let mut albums: Vec<Album> = self.session()?.albums.values().cloned().collect();
        albums.sort_by(|a, b| a.created_at.cmp(&b.created_at).then(a.id.cmp(&b.id)));
        Ok(albums)
    }

    fn session(&self) -> Result<&Session> {
        self.session.as_ref().ok_or(CoreError::Locked)
    }

    fn session_mut(&mut self) -> Result<&mut Session> {
        self.session.as_mut().ok_or(CoreError::Locked)
    }

    fn vault_dir(&self, id: VaultId) -> PathBuf {
        self.root.join(VAULTS_DIR).join(id.to_hex())
    }

    /// Every readable vault header, in directory order.
    fn vault_headers(&self) -> Result<Vec<(VaultId, VaultHeader)>> {
        let mut out = Vec::new();
        for entry in fs::read_dir(self.root.join(VAULTS_DIR))? {
            let entry = entry?;
            let Some(id) = entry
                .file_name()
                .to_str()
                .and_then(|n| VaultId::from_hex(n).ok())
            else {
                continue;
            };
            let Ok(bytes) = fs::read(entry.path().join(HEADER_FILE)) else {
                continue;
            };
            if let Ok(header) = VaultHeader::from_bytes(&bytes) {
                out.push((id, header));
            }
        }
        Ok(out)
    }

    /// Fails if `passphrase` opens a vault other than `except`, since one of
    /// the two would become unreachable.
    fn check_passphrase_unused(&self, passphrase: &[u8], except: Option<VaultId>) -> Result<()> {
        for (id, header) in self.vault_headers()? {
            if Some(id) == except {
                continue;
            }
            match header.unlock_with_passphrase(passphrase, self.device_key.as_deref()) {
                Ok(_) => return Err(CoreError::PassphraseInUse),
                // Can't tell now, but it might open later.
                Err(e @ CoreError::DeviceKey(DeviceKeyError::Unavailable)) => return Err(e),
                Err(_) => {}
            }
        }
        Ok(())
    }

    fn unlock_by<F>(&mut self, try_unlock: F) -> Result<VaultId>
    where
        F: Fn(&VaultHeader) -> Result<MasterKey>,
    {
        self.lock();
        let mut found = None;
        let mut failure = CoreError::Decrypt;
        let headers = self.vault_headers()?;
        let several = headers.len() > 1;
        // No early exit: try every vault so timing does not show which matched.
        for (id, header) in headers {
            match try_unlock(&header) {
                Ok(master_key) if found.is_none() => found = Some((id, header, master_key)),
                Err(e @ CoreError::DeviceKey(_)) => failure = e,
                _ => {}
            }
        }
        let (vault_id, header, master_key) = found.ok_or(failure)?;
        let started = Instant::now();
        let session = Session::load(vault_id, self.vault_dir(vault_id), header, master_key)?;
        if several {
            std::thread::sleep(MIN_LOAD_TIME.saturating_sub(started.elapsed()));
        }
        self.open_session(session);
        Ok(vault_id)
    }

    fn open_session(&mut self, mut session: Session) {
        self.sessions += 1;
        session.serial = self.sessions;
        self.session = Some(session);
        self.failed_before_unlock = self.attempts.failures();
        self.attempts.clear();
    }
}

impl Session {
    fn empty(
        vault_id: VaultId,
        dir: PathBuf,
        header: VaultHeader,
        master_key: MasterKey,
        recovery_confirmed: bool,
    ) -> Self {
        Self {
            vault_id,
            dir,
            header,
            master_key,
            items: HashMap::new(),
            albums: HashMap::new(),
            index: OnceLock::new(),
            settings: VaultSettings {
                id: ItemId::random(),
                recovery_confirmed,
                camera_keeps_location: false,
                backup_passphrase: false,
                backup_slot: None,
                decoy: None,
                expiry: ExpirySettings::default(),
            },
            skipped_records: 0,
            change_allowed: false,
            in_setup: false,
            new_recovery: None,
            changes: 0,
            last_change: 0,
            serial: 0,
            reader: Mutex::new(None),
        }
    }

    fn load(
        vault_id: VaultId,
        dir: PathBuf,
        header: VaultHeader,
        master_key: MasterKey,
    ) -> Result<Self> {
        fs::create_dir_all(dir.join(RECORDS_DIR))?;
        fs::create_dir_all(dir.join(BLOBS_DIR))?;
        // Vaults made before the settings record existed have none; their
        // phrase was confirmed with a checkbox.
        let mut session = Self::empty(vault_id, dir, header, master_key, true);

        for entry in fs::read_dir(session.dir.join(RECORDS_DIR))? {
            let entry = entry?;
            let path = entry.path();
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            if name.ends_with(fsutil::TMP_SUFFIX) {
                fsutil::secure_delete(&path)?; // interrupted write
                continue;
            }
            let Ok(record_id) = ItemId::from_hex(name) else {
                continue;
            };
            match session.read_record(&path, record_id.as_bytes()) {
                Ok(Record::Item(meta)) if meta.id == record_id => {
                    session.items.insert(meta.id, meta);
                }
                Ok(Record::Album(album)) if album.id.as_bytes() == record_id.as_bytes() => {
                    session.albums.insert(album.id, album);
                }
                Ok(Record::Settings(settings)) if settings.id == record_id => {
                    session.settings = settings;
                }
                _ => session.skipped_records += 1,
            }
        }

        session.remove_orphan_blobs()?;
        Ok(session)
    }

    fn prepare_import<R: Read>(
        &self,
        mut input: R,
        request: &mut ImportRequest,
    ) -> Result<PreparedImport> {
        let name = valid_name(&request.name)?;
        if let Some(album) = request.album {
            if !self.albums.contains_key(&album) {
                return Err(CoreError::NotFound);
            }
        }

        let mut blobs = PendingBlobs::default();
        let content_blob = BlobId::random();
        blobs.0.push(self.blob_path(content_blob));
        let mut thumbnail = request
            .thumbnail
            .take()
            .map(Zeroizing::new)
            .and_then(|source| thumbnail::make_thumbnail(&source))
            .or_else(|| thumbnail::make_thumbnail(request.pages.first()?));
        let mut pages = Vec::with_capacity(request.pages.len());
        for page in &request.pages {
            let blob = BlobId::random();
            blobs.0.push(self.blob_path(blob));
            let size = self.write_blob(blob, &page[..])?;
            pages.push(PageMeta {
                blob,
                size,
                text: None,
                boxes: None,
            });
        }
        if let Some(fields) = &mut request.document {
            fields.tidy();
        }

        let size = if request.item_type == ItemType::Photo && thumbnail.is_none() {
            let mut buffer = Zeroizing::new(Vec::new());
            input
                .by_ref()
                .take(MAX_PHOTO_IN_MEMORY + 1)
                .read_to_end(&mut buffer)?;
            if buffer.len() as u64 <= MAX_PHOTO_IN_MEMORY {
                thumbnail = thumbnail::make_thumbnail(&buffer);
                self.write_blob(content_blob, &buffer[..])?
            } else {
                self.write_blob(content_blob, Cursor::new(&buffer[..]).chain(input))?
            }
        } else {
            self.write_blob(content_blob, input)?
        };

        let (thumbnail_blob, thumbnail_size) = match thumbnail {
            Some(thumb) => {
                let blob = BlobId::random();
                blobs.0.push(self.blob_path(blob));
                (Some(blob), Some(self.write_blob(blob, &thumb[..])?))
            }
            None => (None, None),
        };

        Ok(PreparedImport {
            session: self.serial,
            meta: ItemMeta {
                id: ItemId::random(),
                item_type: request.item_type,
                name,
                album: request.album,
                created_at: request.created_at,
                size,
                content_blob,
                thumbnail_blob,
                thumbnail_size,
                document: request.document.take(),
                ocr_text: request.ocr_text.take(),
                pages,
            },
            blobs,
        })
    }

    /// Encrypts `input`, padded, into a new blob file. Returns the size of
    /// `input`.
    fn write_blob<R: Read>(&self, blob: BlobId, input: R) -> Result<u64> {
        let path = self.blob_path(blob);
        let (file, tmp) = fsutil::create_tmp(&path)?;
        let mut writer = BufWriter::new(file);
        let mut input = Padded::new(input);
        let written = encrypt_file(
            &self.master_key,
            &self.blob_file_id(blob),
            &mut input,
            &mut writer,
        )
        .and_then(|_| {
            let file = writer
                .into_inner()
                .map_err(|e| CoreError::from(e.into_error()))?;
            fsutil::commit_tmp(file, &tmp, &path)?;
            Ok(input.content_len())
        });
        if written.is_err() {
            let _ = fsutil::secure_delete(&tmp);
        }
        written
    }

    /// Decrypts a small blob into memory and takes the padding off. Blobs
    /// from before padding have no known `size`.
    fn read_blob(&self, blob: BlobId, size: Option<u64>) -> Result<Zeroizing<Vec<u8>>> {
        let sealed = fs::read(self.blob_path(blob))?;
        let mut content = decrypt_bytes(&self.master_key, &self.blob_file_id(blob), &sealed)?;
        if let Some(size) = size {
            let size = usize::try_from(size).map_err(|_| CoreError::Malformed)?;
            if content.len() < size {
                return Err(CoreError::Decrypt);
            }
            content.truncate(size);
        }
        Ok(content)
    }

    /// Writes an item record and updates the in-memory state and index.
    fn save_item(&mut self, meta: ItemMeta) -> Result<()> {
        self.write_record(meta.id.as_bytes(), &RecordRef::Item(&meta))?;
        let old = self.items.remove(&meta.id);
        if let Some(index) = self.index.get_mut() {
            if let Some(old) = old {
                index.remove(&old);
            }
            index.insert(&meta);
        }
        self.items.insert(meta.id, meta);
        Ok(())
    }

    fn save_album(&mut self, album: Album) -> Result<()> {
        self.write_record(album.id.as_bytes(), &RecordRef::Album(&album))?;
        self.albums.insert(album.id, album);
        Ok(())
    }

    /// Uses up what [`VaultStore::verify_passphrase`] allowed, and counts it
    /// for the delay.
    fn spend_change(&mut self) {
        self.change_allowed = false;
        self.changes = self.changes.saturating_add(1);
        self.last_change = now();
    }

    fn change_settings(&mut self, change: impl FnOnce(&mut VaultSettings)) -> Result<()> {
        let previous = self.settings.clone();
        change(&mut self.settings);
        let result = self.write_settings();
        if result.is_err() {
            self.settings = previous;
        }
        result
    }

    fn write_settings(&self) -> Result<()> {
        self.write_record(
            self.settings.id.as_bytes(),
            &RecordRef::Settings(&self.settings),
        )
    }

    /// Notes that the last sealed backup head is out of date. Before the
    /// change itself, so a crash in between can't lose the note.
    fn mark_changed(&self) -> Result<()> {
        BackupDir::of(&self.dir).mark_changed()
    }

    fn write_header(&self, header: &VaultHeader) -> Result<()> {
        self.mark_changed()?;
        fsutil::write_atomic(&self.dir.join(HEADER_FILE), &header.to_bytes())
    }

    /// Makes a passphrase slot from before the device key need that key, now
    /// that the passphrase is known. The new header replaces the old one in
    /// one step.
    fn bind_passphrase(&mut self, passphrase: &[u8], device: Option<&dyn DeviceKey>) -> Result<()> {
        if self.header.is_device_bound() {
            return Ok(());
        }
        let Some(device) = device_key::usable(device) else {
            return Ok(());
        };
        if self.settings.backup_passphrase && self.settings.backup_slot.is_none() {
            let slot = self.header.own_portable_slot();
            self.change_settings(|s| s.backup_slot = slot)?;
        }
        self.update_header(|header, mk| {
            header.change_passphrase(mk, passphrase, header.kdf_params(), Some(device))?;
            // Read it back before the old one goes.
            header.unlock_with_passphrase(passphrase, Some(device))?;
            Ok(())
        })
    }

    /// Applies `change` to the key slots and stores them. Nothing changes,
    /// in memory or on disk, if either step fails.
    fn update_header<T>(
        &mut self,
        change: impl FnOnce(&mut VaultHeader, &MasterKey) -> Result<T>,
    ) -> Result<T> {
        let mut header = self.header.clone();
        let out = change(&mut header, &self.master_key)?;
        self.write_header(&header)?;
        self.header = header;
        Ok(out)
    }

    fn write_record(&self, record_id: &[u8; 16], record: &RecordRef<'_>) -> Result<()> {
        self.mark_changed()?;
        let file = RecordFileRef {
            v: RECORD_VERSION,
            record,
        };
        let json = Zeroizing::new(serde_json::to_vec(&file).map_err(|_| CoreError::Encrypt)?);
        let plaintext = pad_json(&json, padded_record_len);
        let sealed = aead::seal(
            self.master_key.secret(),
            &plaintext,
            &self.record_aad(record_id),
        )?;
        fsutil::write_atomic(&self.record_path(record_id), &sealed)
    }

    fn read_record(&self, path: &Path, record_id: &[u8; 16]) -> Result<Record> {
        let sealed = fs::read(path)?;
        let plaintext = aead::open(
            self.master_key.secret(),
            &sealed,
            &self.record_aad(record_id),
        )?;
        let file: RecordFile =
            serde_json::from_slice(&plaintext).map_err(|_| CoreError::Malformed)?;
        if file.v != RECORD_VERSION {
            return Err(CoreError::UnsupportedVersion(file.v));
        }
        Ok(file.record)
    }

    /// Deletes blobs no record refers to (left by an interrupted import or
    /// delete), and leftover temp files. Skipped when any record failed to
    /// decrypt, so a corrupted record never causes its data to be deleted.
    fn remove_orphan_blobs(&self) -> Result<()> {
        let mut referenced = std::collections::HashSet::new();
        for meta in self.items.values() {
            referenced.extend(meta.blobs());
        }
        for entry in fs::read_dir(self.dir.join(BLOBS_DIR))? {
            let entry = entry?;
            let name = entry.file_name();
            let Some(name) = name.to_str() else { continue };
            let orphan = if name.ends_with(fsutil::TMP_SUFFIX) {
                true
            } else {
                match BlobId::from_hex(name) {
                    Ok(blob) => self.skipped_records == 0 && !referenced.contains(&blob),
                    Err(_) => false,
                }
            };
            if orphan {
                fsutil::secure_delete(&entry.path())?;
            }
        }
        Ok(())
    }

    fn record_aad(&self, record_id: &[u8; 16]) -> Vec<u8> {
        let mut aad = LABEL_RECORD.to_vec();
        aad.extend_from_slice(self.vault_id.as_bytes());
        aad.extend_from_slice(record_id);
        aad
    }

    fn record_path(&self, record_id: &[u8; 16]) -> PathBuf {
        let hex: String = record_id.iter().map(|b| format!("{b:02x}")).collect();
        self.dir.join(RECORDS_DIR).join(hex)
    }

    fn blob_path(&self, blob: BlobId) -> PathBuf {
        self.dir.join(BLOBS_DIR).join(blob.to_hex())
    }

    fn blob_file_id(&self, blob: BlobId) -> [u8; 32] {
        blob_file_id(self.vault_id, blob)
    }
}

/// File id bound into each blob: vault id || blob id.
pub(crate) fn blob_file_id(vault: VaultId, blob: BlobId) -> [u8; 32] {
    let mut id = [0u8; 32];
    id[..16].copy_from_slice(vault.as_bytes());
    id[16..].copy_from_slice(blob.as_bytes());
    id
}

#[derive(serde::Serialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
enum RecordRef<'a> {
    Item(&'a ItemMeta),
    Album(&'a Album),
    Settings(&'a VaultSettings),
}

#[derive(serde::Serialize)]
struct RecordFileRef<'a> {
    v: u8,
    record: &'a RecordRef<'a>,
}

fn sorted<'a>(items: impl Iterator<Item = &'a ItemMeta>) -> Vec<ItemMeta> {
    let mut out: Vec<ItemMeta> = items.cloned().collect();
    out.sort_by(|a, b| b.created_at.cmp(&a.created_at).then(a.id.cmp(&b.id)));
    out
}

fn valid_name(name: &str) -> Result<String> {
    let trimmed = name.trim();
    if trimmed.is_empty() {
        Err(CoreError::InvalidInput)
    } else {
        Ok(trimmed.to_string())
    }
}

pub(crate) fn now() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_secs() as i64)
        .unwrap_or(0)
}

#[cfg(test)]
mod decoy_tests;
#[cfg(test)]
mod device_tests;
#[cfg(test)]
mod document_tests;
#[cfg(test)]
mod tests;
