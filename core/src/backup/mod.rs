//! Encrypted backup of a vault to storage we don't trust, and restore.
//!
//! This module holds no network code. Storage is a [`Remote`], which the app
//! implements (Google Drive on Android) and the tests fake.
//!
//! What is stored remotely, per vault:
//!
//! ```text
//! <vault id>-b-<blob id>            a blob, byte for byte as on disk
//! <vault id>-h-<generation>-<tag>   the head: key slots and the sealed manifest
//! ```
//!
//! Blobs never change once written, so a backup is incremental by
//! construction: only blobs that are missing remotely are uploaded. The head
//! goes last and lists every blob it needs, so an interrupted backup leaves
//! the previous one intact.
//!
//! The head can only be sealed while the vault is open, but uploads must
//! also run while it is locked. So the store writes the sealed head and a
//! [`Plan`](files::Plan) of what to upload when it locks (see
//! `store::VaultStore::prepare_backup`), and [`run`] needs no key.

pub(crate) mod files;
pub(crate) mod head;
mod restore;
mod run;

pub use files::{BackupProblem, BackupStatus};
pub use restore::{fetch_heads, BackupSummary, OpenedBackup, RestoreReport, RestoreSecret};
pub(crate) use restore::{open as restore_open, restoring_dir as restore_dir};
pub use run::{needs, pending, run, Needs, RunReport};

use std::path::Path;

/// A file in the backup storage.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteFile {
    /// The storage's own id for it.
    pub id: String,
    /// The name we gave it.
    pub name: String,
    /// Size in bytes.
    pub size: u64,
}

/// Why the backup storage failed.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum RemoteError {
    /// No connection, or a temporary failure. Trying later helps.
    Unavailable,
    /// The user has to sign in or give permission again.
    SignIn,
    /// The user's storage is full.
    Full,
    /// Stopped by the caller.
    Cancelled,
    /// Anything else.
    Failed,
}

/// Storage for backups. It only ever sees ciphertext and random names.
pub trait Remote {
    /// Every file we stored there.
    fn list(&mut self) -> Result<Vec<RemoteFile>, RemoteError>;
    /// Stores the file at `path` as `name`. It must appear complete or not
    /// at all.
    fn upload(&mut self, name: &str, path: &Path) -> Result<(), RemoteError>;
    /// Writes a stored file to `path`, stopping with an error if it is
    /// longer than `max` bytes.
    fn download(&mut self, id: &str, path: &Path, max: u64) -> Result<(), RemoteError>;
    /// Deletes a stored file. One that is already gone is not an error.
    fn delete(&mut self, id: &str) -> Result<(), RemoteError>;
    /// Bytes done and in total, before each file and at the end.
    fn progress(&mut self, _done: u64, _total: u64) {}
    /// Whether to stop at the next opportunity.
    fn cancelled(&self) -> bool {
        false
    }
}

#[cfg(test)]
mod tests;
