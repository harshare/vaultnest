//! Names of remote files, and the local files that track a vault's backup.
//!
//! ```text
//! <vault>/backup/state     settings and result of the last run (JSON)
//! <vault>/backup/plan      what the current head needs uploaded (JSON)
//! <vault>/backup/<head>    the sealed head, named as it will be remotely
//! <vault>/backup/changed   the vault changed since the head was written
//! ```
//!
//! None of these is encrypted, because backups also run while the vault is
//! locked. They hold only what the file system or the backup provider shows
//! anyway: random ids, sizes and when the last backup was.

use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use serde::{Deserialize, Serialize};

use crate::aead::random_array;
use crate::error::{CoreError, Result};
use crate::store::fsutil;
use crate::store::model::{BlobId, VaultId};

const BACKUP_DIR: &str = "backup";
const STATE_FILE: &str = "state";
const PLAN_FILE: &str = "plan";
const CHANGED_FILE: &str = "changed";

/// Guards read-modify-write of state files: the app and a background backup
/// share them, in one process.
static STATE_LOCK: Mutex<()> = Mutex::new(());

/// Name of a head: its generation counts up, and the random tag tells apart
/// two phones that reach the same generation.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub(crate) struct HeadName {
    pub generation: u64,
    pub tag: u64,
    pub vault: VaultId,
}

impl HeadName {
    pub fn new(vault: VaultId, generation: u64) -> Self {
        Self {
            generation,
            tag: u64::from_be_bytes(random_array()),
            vault,
        }
    }

    pub fn to_name(self) -> String {
        format!(
            "{}-h-{:016x}-{:016x}",
            self.vault.to_hex(),
            self.generation,
            self.tag
        )
    }

    pub fn parse(name: &str) -> Option<Self> {
        let mut parts = name.split('-');
        let vault = VaultId::from_hex(parts.next()?).ok()?;
        if parts.next()? != "h" {
            return None;
        }
        let generation = u64::from_str_radix(parts.next()?, 16).ok()?;
        let tag = u64::from_str_radix(parts.next()?, 16).ok()?;
        let parsed = Self {
            generation,
            tag,
            vault,
        };
        // Only the exact form we write.
        (parsed.to_name() == name).then_some(parsed)
    }
}

pub(crate) fn blob_name(vault: VaultId, blob: BlobId) -> String {
    format!("{}-b-{}", vault.to_hex(), blob.to_hex())
}

/// Whether a remote file belongs to `vault`.
pub(crate) fn belongs_to(name: &str, vault: VaultId) -> bool {
    name.strip_prefix(&vault.to_hex())
        .is_some_and(|rest| rest.starts_with("-b-") || rest.starts_with("-h-"))
}

/// A blob and its size on disk (ciphertext).
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct BlobEntry {
    pub id: BlobId,
    pub size: u64,
}

/// What must be stored remotely for the head called `head` to be complete.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct Plan {
    pub head: String,
    /// When the head was made (Unix seconds).
    pub created_at: i64,
    pub blobs: Vec<BlobEntry>,
}

/// Why backups are not going through, or something the user should know.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BackupProblem {
    /// The user has to sign in or give permission again.
    SignIn,
    /// The user's storage is full.
    StorageFull,
    /// Another phone has backed up this vault since. Backing up here would
    /// replace what it stored, so nothing is uploaded until the user decides.
    OtherPhone,
    /// Items in the vault can't be read. The last good backup is kept.
    Damaged,
    /// The stored backup was older than the last one made here. It has been
    /// replaced; the user should know that someone may have tampered with it.
    RolledBack,
    /// Anything else.
    Failed,
}

/// Backup of the open vault, for the settings screen.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BackupStatus {
    /// Upload only on Wi-Fi (an unmetered network).
    pub wifi_only: bool,
    /// Whether the PIN, pattern or passphrase opens the backup, or only the
    /// recovery phrase.
    pub passphrase_opens: bool,
    /// When the newest complete backup was made (Unix seconds). A restore
    /// shows the same time, so that the user can compare them.
    pub last_backup: Option<i64>,
    /// When a run last found that backup complete and nothing new to add
    /// (Unix seconds).
    pub last_checked: Option<i64>,
    /// Its size in bytes.
    pub size: u64,
    /// Whether something is waiting to be uploaded.
    pub pending: bool,
    /// Whether the backup is turned off and still being deleted.
    pub deleting: bool,
    /// What went wrong last time, if anything.
    pub problem: Option<BackupProblem>,
}

/// Contents of the state file. Backup is on if the file exists and
/// `deleting` is not set.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub(crate) struct State {
    pub wifi_only: bool,
    #[serde(default)]
    pub deleting: bool,
    /// The newest head we know to be stored remotely.
    #[serde(default)]
    pub head: Option<String>,
    /// The other phone's head, if there is one (see
    /// [`BackupProblem::OtherPhone`]).
    #[serde(default)]
    pub other_head: Option<String>,
    #[serde(default)]
    pub last_backup: Option<i64>,
    #[serde(default)]
    pub last_checked: Option<i64>,
    #[serde(default)]
    pub size: u64,
    #[serde(default)]
    pub problem: Option<BackupProblem>,
}

impl State {
    pub fn new(wifi_only: bool) -> Self {
        Self {
            wifi_only,
            deleting: false,
            head: None,
            other_head: None,
            last_backup: None,
            last_checked: None,
            size: 0,
            problem: None,
        }
    }
}

/// The backup directory of one vault.
#[derive(Debug, Clone)]
pub(crate) struct BackupDir {
    dir: PathBuf,
}

impl BackupDir {
    pub fn of(vault_dir: &Path) -> Self {
        Self {
            dir: vault_dir.join(BACKUP_DIR),
        }
    }

    /// `None` if backup was never turned on, or is off again.
    pub fn state(&self) -> Result<Option<State>> {
        read_json(&self.dir.join(STATE_FILE))
    }

    /// Turns backup on, or replaces its state.
    pub fn write_state(&self, state: &State) -> Result<()> {
        let _guard = STATE_LOCK.lock().unwrap_or_else(PoisonError::into_inner);
        fs::create_dir_all(&self.dir)?;
        write_json(&self.dir.join(STATE_FILE), state)
    }

    /// Changes the state. Does nothing if backup is off, so a background
    /// run can't turn it on again.
    pub fn update_state(&self, change: impl FnOnce(&mut State)) -> Result<()> {
        let _guard = STATE_LOCK.lock().unwrap_or_else(PoisonError::into_inner);
        if let Some(mut state) = self.state()? {
            change(&mut state);
            write_json(&self.dir.join(STATE_FILE), &state)?;
        }
        Ok(())
    }

    /// Forgets everything about the backup, if it is still to be deleted.
    pub fn remove_if_deleting(&self) -> Result<()> {
        let _guard = STATE_LOCK.lock().unwrap_or_else(PoisonError::into_inner);
        if self.state()?.is_some_and(|s| s.deleting) {
            fs::remove_dir_all(&self.dir)?;
        }
        Ok(())
    }

    pub fn is_changed(&self) -> bool {
        self.dir.join(CHANGED_FILE).exists()
    }

    /// Notes that the head no longer matches the vault. Survives a crash.
    pub fn mark_changed(&self) -> Result<()> {
        if self.dir.exists() && !self.is_changed() {
            fsutil::write_atomic(&self.dir.join(CHANGED_FILE), b"")?;
        }
        Ok(())
    }

    pub fn plan(&self) -> Result<Option<Plan>> {
        read_json(&self.dir.join(PLAN_FILE))
    }

    pub fn head_path(&self, name: &str) -> PathBuf {
        self.dir.join(name)
    }

    /// Stores a new head and its plan. The plan is what makes it current.
    pub fn write_plan(&self, plan: &Plan, head: &[u8]) -> Result<()> {
        fsutil::write_atomic(&self.head_path(&plan.head), head)?;
        write_json(&self.dir.join(PLAN_FILE), plan)?;
        for entry in fs::read_dir(&self.dir)? {
            let name = entry?.file_name();
            let Some(name) = name.to_str() else { continue };
            if HeadName::parse(name).is_some() && name != plan.head {
                fs::remove_file(self.dir.join(name))?;
            }
        }
        match fs::remove_file(self.dir.join(CHANGED_FILE)) {
            Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
            _ => {}
        }
        self.update_state(|s| {
            if s.problem == Some(BackupProblem::Damaged) {
                s.problem = None;
            }
        })
    }
}

fn read_json<T: serde::de::DeserializeOwned>(path: &Path) -> Result<Option<T>> {
    match fs::read(path) {
        Ok(bytes) => serde_json::from_slice(&bytes)
            .map(Some)
            .map_err(|_| CoreError::Malformed),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}

fn write_json<T: Serialize>(path: &Path, value: &T) -> Result<()> {
    let bytes = serde_json::to_vec(value).map_err(|_| CoreError::Encrypt)?;
    fsutil::write_atomic(path, &bytes)
}
