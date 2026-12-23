//! Restoring a vault from its backup.
//!
//! Three steps, so that no key is needed while talking to the network for
//! the first one, and the app can show what it found before a long download:
//!
//! 1. [`fetch_heads`] downloads the newest head of every backup.
//! 2. `VaultStore::open_backup` finds the one the user's secret opens.
//! 3. [`OpenedBackup::download`] fetches its blobs and decrypts each one to
//!    check it. Then `VaultStore::finish_restore` puts the vault in place.
//!
//! Everything goes to `<root>/restoring` first, as ciphertext. An interrupted
//! restore continues from what is already there.

use std::collections::{HashMap, HashSet};
use std::fs::{self, File};
use std::io::{self, BufReader, Write};
use std::path::{Path, PathBuf};

use super::files::{blob_name, HeadName};
use super::head::{open_manifest, read_header, Manifest, MAX_HEAD_LEN};
use super::{Remote, RemoteError};
use crate::error::{CoreError, Result};
use crate::file::decrypt_file;
use crate::keys::MasterKey;
use crate::recovery::RecoveryPhrase;
use crate::store::model::{BlobId, ItemMeta, Record, VaultId};
use crate::store::{blob_file_id, fsutil, BLOBS_DIR};
use crate::vault::VaultHeader;

const RESTORING_DIR: &str = "restoring";

/// What the user typed to open a backup.
#[derive(Debug, Clone, Copy)]
pub enum RestoreSecret<'a> {
    /// The PIN, pattern or passphrase. Works only if the backup allows it.
    Passphrase(&'a [u8]),
    /// The 24 words.
    Recovery(&'a RecoveryPhrase),
}

/// What an opened backup holds.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BackupSummary {
    /// When it was made (Unix seconds). The only sign, on a new phone, that
    /// the storage returned an old backup.
    pub created_at: i64,
    /// Number of items.
    pub items: usize,
    /// Size of all blobs in bytes.
    pub size: u64,
}

/// Result of [`OpenedBackup::download`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct RestoreReport {
    /// Items whose content is missing from the backup or damaged. All others
    /// are downloaded and verified.
    pub damaged_items: usize,
}

/// A backup the user's secret opened. Holds the vault's master key, so drop
/// it when the app goes to the background.
pub struct OpenedBackup {
    pub(crate) name: HeadName,
    pub(crate) header: VaultHeader,
    pub(crate) master_key: MasterKey,
    pub(crate) manifest: Manifest,
    pub(crate) by_recovery: bool,
    /// Where the vault is put together.
    pub(crate) dir: PathBuf,
    /// Set by a completed download.
    pub(crate) damaged: Option<HashSet<BlobId>>,
}

impl core::fmt::Debug for OpenedBackup {
    fn fmt(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
        f.write_str("OpenedBackup([REDACTED])")
    }
}

pub(crate) fn restoring_dir(root: &Path) -> PathBuf {
    root.join(RESTORING_DIR)
}

/// Downloads the newest head of every backup in the storage, without
/// needing any secret. Fails with [`CoreError::BackupNotFound`] if there is
/// none.
pub fn fetch_heads(root: &Path, remote: &mut dyn Remote) -> Result<()> {
    let mut newest: HashMap<VaultId, (HeadName, String, u64)> = HashMap::new();
    for file in remote.list()? {
        let Some(name) = HeadName::parse(&file.name) else {
            continue;
        };
        let best = newest.get(&name.vault);
        if best.is_none_or(|(b, _, _)| *b < name) {
            newest.insert(name.vault, (name, file.id, file.size));
        }
    }
    if newest.is_empty() {
        return Err(CoreError::BackupNotFound);
    }
    let dir = restoring_dir(root);
    fs::create_dir_all(&dir)?;
    // Older heads from an earlier attempt.
    for (name, path) in local_heads(&dir)? {
        if newest.get(&name.vault).is_none_or(|(n, _, _)| *n != name) {
            fs::remove_file(path)?;
        }
    }
    for (name, id, size) in newest.into_values() {
        if size > MAX_HEAD_LEN {
            return Err(CoreError::Malformed);
        }
        let path = dir.join(name.to_name());
        if fs::metadata(&path).is_ok_and(|m| m.len() == size) {
            continue;
        }
        fetch(remote, &id, &path, size)?;
    }
    Ok(())
}

/// Tries `secret` on every fetched head, with no early exit.
pub(crate) fn open(root: &Path, secret: RestoreSecret<'_>) -> Result<OpenedBackup> {
    let dir = restoring_dir(root);
    let mut found = None;
    for (name, path) in local_heads(&dir)? {
        let head = fs::read(path)?;
        let Ok(header) = read_header(name, &head) else {
            continue;
        };
        let key = match secret {
            RestoreSecret::Passphrase(p) => header.unlock_with_passphrase(p, None),
            RestoreSecret::Recovery(p) => header.unlock_with_recovery_phrase(p),
        };
        if let (Ok(master_key), None) = (key, &found) {
            found = Some((name, header, master_key, head));
        }
    }
    let (name, header, master_key, head) = found.ok_or(CoreError::Decrypt)?;
    let manifest = open_manifest(&master_key, &head)?;
    Ok(OpenedBackup {
        dir: dir.join(name.vault.to_hex()),
        name,
        header,
        master_key,
        manifest,
        by_recovery: matches!(secret, RestoreSecret::Recovery(_)),
        damaged: None,
    })
}

impl OpenedBackup {
    /// What it holds.
    pub fn summary(&self) -> BackupSummary {
        BackupSummary {
            created_at: self.manifest.created_at,
            items: self.items().count(),
            size: self.manifest.blobs.iter().map(|b| b.size).sum(),
        }
    }

    /// Downloads every blob that isn't here yet, and checks each one by
    /// decrypting it. A damaged one doesn't stop the others.
    pub fn download(&mut self, remote: &mut dyn Remote) -> Result<RestoreReport> {
        self.damaged = None;
        let blobs = self.dir.join(BLOBS_DIR);
        fs::create_dir_all(&blobs)?;
        let stored: HashMap<(String, u64), String> = remote
            .list()?
            .into_iter()
            .map(|f| ((f.name, f.size), f.id))
            .collect();
        let total = self.manifest.blobs.iter().map(|b| b.size).sum();
        let mut done = 0;
        let mut damaged = HashSet::new();
        for blob in &self.manifest.blobs {
            remote.progress(done, total);
            let path = blobs.join(blob.id.to_hex());
            let here = fs::metadata(&path).is_ok_and(|m| m.len() == blob.size)
                && self.verify(&path, blob.id, remote)?;
            if !here {
                let key = (blob_name(self.name.vault, blob.id), blob.size);
                match stored.get(&key) {
                    Some(id) => {
                        fetch(remote, id, &path, blob.size)?;
                        if !self.verify(&path, blob.id, remote)? {
                            fs::remove_file(&path)?;
                            damaged.insert(blob.id);
                        }
                    }
                    None => {
                        damaged.insert(blob.id);
                    }
                }
            }
            done += blob.size;
        }
        remote.progress(total, total);
        let damaged_items = self
            .items()
            .filter(|item| {
                // Without its thumbnail, an item is still complete.
                damaged.contains(&item.content_blob)
                    || item.pages.iter().any(|p| damaged.contains(&p.blob))
            })
            .count();
        self.damaged = Some(damaged);
        Ok(RestoreReport { damaged_items })
    }

    /// Every item.
    fn items(&self) -> impl Iterator<Item = &ItemMeta> + '_ {
        self.manifest.records.iter().filter_map(|r| match r {
            Record::Item(meta) => Some(meta),
            _ => None,
        })
    }

    /// Whether a downloaded blob decrypts in full.
    fn verify(&self, path: &Path, blob: BlobId, remote: &dyn Remote) -> Result<bool> {
        let input = BufReader::new(File::open(path)?);
        let id = blob_file_id(self.name.vault, blob);
        match decrypt_file(&self.master_key, &id, input, Discard(remote)) {
            Ok(_) => Ok(true),
            Err(_) if remote.cancelled() => Err(RemoteError::Cancelled.into()),
            Err(CoreError::Io(e)) => Err(CoreError::Io(e)),
            Err(_) => Ok(false),
        }
    }
}

/// Throws plaintext away, and fails once the user has cancelled.
struct Discard<'a>(&'a dyn Remote);

impl Write for Discard<'_> {
    fn write(&mut self, buf: &[u8]) -> io::Result<usize> {
        if self.0.cancelled() {
            // Not `Interrupted`, which callers retry.
            return Err(io::ErrorKind::ConnectionAborted.into());
        }
        Ok(buf.len())
    }

    fn flush(&mut self) -> io::Result<()> {
        Ok(())
    }
}

/// Downloads to a temporary file first, so `path` is only ever complete.
fn fetch(remote: &mut dyn Remote, id: &str, path: &Path, size: u64) -> Result<()> {
    if remote.cancelled() {
        return Err(RemoteError::Cancelled.into());
    }
    let tmp = fsutil::tmp_path(path);
    let fetched = remote.download(id, &tmp, size).map_err(CoreError::from);
    let committed = fetched.and_then(|()| {
        let file = File::options().write(true).open(&tmp)?;
        if file.metadata()?.len() != size {
            return Err(RemoteError::Unavailable.into());
        }
        fsutil::commit_tmp(file, &tmp, path)
    });
    if committed.is_err() {
        let _ = fs::remove_file(&tmp);
    }
    committed
}

fn local_heads(dir: &Path) -> Result<Vec<(HeadName, PathBuf)>> {
    let mut out = Vec::new();
    let entries = match fs::read_dir(dir) {
        Err(e) if e.kind() == io::ErrorKind::NotFound => return Ok(out),
        entries => entries?,
    };
    for entry in entries {
        let entry = entry?;
        if let Some(name) = entry.file_name().to_str().and_then(HeadName::parse) {
            out.push((name, entry.path()));
        }
    }
    Ok(out)
}
