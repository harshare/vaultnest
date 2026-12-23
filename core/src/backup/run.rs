//! Uploading backups. Needs no key: works on ciphertext and the plan.

use std::collections::{BTreeSet, HashMap, HashSet};
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::{Mutex, PoisonError};

use super::files::{belongs_to, blob_name, BackupDir, BackupProblem, HeadName, Plan, State};
use super::{Remote, RemoteError, RemoteFile};
use crate::error::{CoreError, Result};
use crate::store::model::VaultId;
use crate::store::{now, BLOBS_DIR, VAULTS_DIR};

/// Roots with an active run: one at a time, whoever starts it.
static RUNNING: Mutex<BTreeSet<PathBuf>> = Mutex::new(BTreeSet::new());

struct Running(PathBuf);

impl Running {
    fn start(root: &Path) -> Result<Self> {
        let mut running = RUNNING.lock().unwrap_or_else(PoisonError::into_inner);
        if !running.insert(root.to_owned()) {
            return Err(CoreError::BackupBusy);
        }
        Ok(Self(root.to_owned()))
    }
}

impl Drop for Running {
    fn drop(&mut self) {
        let mut running = RUNNING.lock().unwrap_or_else(PoisonError::into_inner);
        running.remove(&self.0);
    }
}

/// What the backups that are turned on need in order to run.
#[derive(Debug, Clone, Copy, PartialEq, Eq, PartialOrd, Ord)]
pub enum Needs {
    /// No vault has backup turned on.
    Nothing,
    /// Only an unmetered network (Wi-Fi) will do.
    Wifi,
    /// Any network.
    Network,
}

/// What [`run`] did.
#[derive(Debug, Clone, Copy, Default, PartialEq, Eq)]
pub struct RunReport {
    /// Vaults whose backup is now complete.
    pub completed: usize,
    /// Backups waiting for the vault to be opened and locked again, because
    /// it changed while they ran.
    pub stale: usize,
    /// Backups that need the user (see
    /// [`BackupStatus::problem`](super::BackupStatus::problem)).
    pub blocked: usize,
}

/// What the vaults under `root` need for their next backup.
pub fn needs(root: &Path) -> Result<Needs> {
    let mut needs = Needs::Nothing;
    for (_, dir) in vault_dirs(root)? {
        if let Some(state) = BackupDir::of(&dir).state()? {
            needs = needs.max(if state.wifi_only && !state.deleting {
                Needs::Wifi
            } else {
                Needs::Network
            });
        }
    }
    Ok(needs)
}

/// Whether a run now would have something to upload or delete.
pub fn pending(root: &Path) -> Result<bool> {
    for (_, dir) in vault_dirs(root)? {
        let backup = BackupDir::of(&dir);
        let Some(state) = backup.state()? else {
            continue;
        };
        // Waiting for the user, not for a run.
        let blocked = state.problem == Some(BackupProblem::OtherPhone);
        let planned = backup.plan()?.map(|p| p.head);
        if state.deleting || (!blocked && planned != state.head) {
            return Ok(true);
        }
    }
    Ok(false)
}

/// Brings the backup of every vault under `root` up to date with its plan,
/// and deletes the ones turned off. Safe to stop at any point and to repeat.
/// On a `metered` network, vaults set to Wi-Fi only are left out.
///
/// Fails with [`CoreError::BackupBusy`] if another run is active.
pub fn run(root: &Path, metered: bool, remote: &mut dyn Remote) -> Result<RunReport> {
    let _running = Running::start(root)?;
    let mut due = Vec::new();
    for (id, dir) in vault_dirs(root)? {
        let backup = BackupDir::of(&dir);
        match backup.state()? {
            Some(state) if state.deleting || !(metered && state.wifi_only) => {
                due.push((id, dir, backup, state));
            }
            _ => {}
        }
    }
    let mut report = RunReport::default();
    if due.is_empty() {
        return Ok(report);
    }
    let files = match remote.list() {
        Ok(files) => files,
        Err(e) => {
            for (_, _, backup, _) in &due {
                note(backup, e)?;
            }
            return Err(e.into());
        }
    };
    for (id, dir, backup, state) in due {
        let mine = files.iter().filter(|f| belongs_to(&f.name, id));
        let mine: Vec<&RemoteFile> = mine.collect();
        let result = if state.deleting {
            delete_all(&backup, &state, &mine, remote).map(|()| {
                // Of a removed decoy, only the backup's state was left. This
                // fails for any other vault, whose directory isn't empty.
                let _ = fs::remove_dir(&dir);
                Outcome::Completed
            })
        } else {
            Run {
                vault: id,
                blobs: dir.join(BLOBS_DIR),
                backup: &backup,
                remote,
            }
            .run(&state, &mine)
        };
        match result {
            Ok(Outcome::Completed) => report.completed += 1,
            Ok(Outcome::Stale) => report.stale += 1,
            Ok(Outcome::Blocked) => report.blocked += 1,
            Err(CoreError::Remote(e)) => {
                note(&backup, e)?;
                return Err(e.into());
            }
            Err(e) => {
                backup.update_state(|s| s.problem = Some(BackupProblem::Failed))?;
                return Err(e);
            }
        }
    }
    Ok(report)
}

enum Outcome {
    Completed,
    Stale,
    Blocked,
}

struct Run<'a> {
    vault: VaultId,
    blobs: PathBuf,
    backup: &'a BackupDir,
    remote: &'a mut dyn Remote,
}

impl Run<'_> {
    fn run(&mut self, state: &State, stored: &[&RemoteFile]) -> Result<Outcome> {
        let Some(plan) = self.backup.plan()? else {
            return Ok(Outcome::Stale);
        };
        let known = state.head.as_deref().and_then(HeadName::parse);
        let newest = stored.iter().filter_map(|f| HeadName::parse(&f.name)).max();
        let rolled_back = match (newest, known) {
            // Ours; or ours, but we were stopped before noting it.
            (Some(newest), _) if newest.to_name() == plan.head || Some(newest) == known => false,
            (Some(newest), Some(known)) if newest.generation < known.generation => true,
            (Some(newest), _) => {
                self.backup.update_state(|s| {
                    s.problem = Some(BackupProblem::OtherPhone);
                    s.other_head = Some(newest.to_name());
                })?;
                return Ok(Outcome::Blocked);
            }
            // Never backed up, or the user deleted it: store it all again.
            (None, _) => false,
        };

        if !self.upload(&plan, stored)? {
            return Ok(Outcome::Stale);
        }
        let head_size = fs::metadata(self.backup.head_path(&plan.head))?.len();
        // If the vault has changed since, the backup is only as new as its head.
        let completed_at = if self.backup.is_changed() {
            plan.created_at
        } else {
            now()
        };
        let size = plan.blobs.iter().map(|b| b.size).sum::<u64>() + head_size;
        self.backup.update_state(|s| {
            s.head = Some(plan.head.clone());
            s.other_head = None;
            s.last_backup = Some(completed_at);
            s.size = size;
            s.problem = match s.problem {
                // Not solved by this: see `BackupDir::write_plan`.
                Some(BackupProblem::Damaged) => s.problem,
                // Stays until the user has seen it.
                Some(BackupProblem::RolledBack) => s.problem,
                _ => rolled_back.then_some(BackupProblem::RolledBack),
            };
        })?;
        self.remove_old(&plan, head_size, stored);
        Ok(Outcome::Completed)
    }

    /// Uploads what is missing, the head last. Returns false if the vault
    /// changed so that the plan can't be completed.
    fn upload(&mut self, plan: &Plan, stored: &[&RemoteFile]) -> Result<bool> {
        let stored: HashSet<(&str, u64)> =
            stored.iter().map(|f| (f.name.as_str(), f.size)).collect();
        let head = self.backup.head_path(&plan.head);
        let Some(head_size) = size_of(&head)? else {
            return Ok(false);
        };
        let missing: Vec<_> = plan
            .blobs
            .iter()
            .map(|b| (blob_name(self.vault, b.id), b))
            .filter(|(name, b)| !stored.contains(&(name.as_str(), b.size)))
            .collect();
        let total = missing.iter().map(|(_, b)| b.size).sum::<u64>() + head_size;
        let mut done = 0;
        for (name, blob) in missing {
            self.check()?;
            self.remote.progress(done, total);
            let path = self.blobs.join(blob.id.to_hex());
            if size_of(&path)? != Some(blob.size) {
                return Ok(false);
            }
            self.remote.upload(&name, &path)?;
            done += blob.size;
        }
        self.check()?;
        self.remote.progress(done, total);
        // Deleting an item renames its blobs away before overwriting them, so
        // a blob that is still there was intact when we read it.
        for blob in &plan.blobs {
            if size_of(&self.blobs.join(blob.id.to_hex()))? != Some(blob.size) {
                return Ok(false);
            }
        }
        if !stored.contains(&(plan.head.as_str(), head_size)) {
            if self.backup.plan()?.as_ref() != Some(plan) {
                return Ok(false);
            }
            self.remote.upload(&plan.head, &head)?;
        }
        self.remote.progress(total, total);
        Ok(true)
    }

    /// Deletes what the new head doesn't need. What fails is left for the
    /// next run: the backup itself is complete.
    fn remove_old(&mut self, plan: &Plan, head_size: u64, stored: &[&RemoteFile]) {
        let mut keep: HashMap<String, u64> = plan
            .blobs
            .iter()
            .map(|b| (blob_name(self.vault, b.id), b.size))
            .collect();
        keep.insert(plan.head.clone(), head_size);
        for file in stored {
            // Taking it out of `keep` also catches duplicates.
            if keep.get(&file.name) == Some(&file.size) {
                keep.remove(&file.name);
                continue;
            }
            if self.remote.cancelled() || self.remote.delete(&file.id).is_err() {
                return;
            }
        }
    }

    fn check(&self) -> Result<()> {
        if self.remote.cancelled() {
            return Err(RemoteError::Cancelled.into());
        }
        Ok(())
    }
}

/// Deletes a whole backup, the heads first so that nothing can be restored
/// from what is left if this stops.
///
/// If another phone has taken the backup over, it is that phone's now, and
/// this one only forgets it.
fn delete_all(
    backup: &BackupDir,
    state: &State,
    stored: &[&RemoteFile],
    remote: &mut dyn Remote,
) -> Result<()> {
    let known = state.head.as_deref().and_then(HeadName::parse);
    let planned = backup.plan()?.and_then(|p| HeadName::parse(&p.head));
    let newest = stored.iter().filter_map(|f| HeadName::parse(&f.name)).max();
    let ours = newest.is_none()
        || newest == known
        || newest == planned
        || newest.map(|n| n.generation) < known.map(|k| k.generation);
    if !ours {
        return backup.remove_if_deleting();
    }
    let (heads, blobs): (Vec<&RemoteFile>, Vec<&RemoteFile>) = stored
        .iter()
        .partition(|f| HeadName::parse(&f.name).is_some());
    for file in heads.into_iter().chain(blobs) {
        // Stop if the user turned backup on again.
        if !backup.state()?.is_some_and(|s| s.deleting) {
            return Ok(());
        }
        if remote.cancelled() {
            return Err(RemoteError::Cancelled.into());
        }
        remote.delete(&file.id)?;
    }
    backup.remove_if_deleting()
}

/// Notes a failure the user can do something about.
fn note(backup: &BackupDir, error: RemoteError) -> Result<()> {
    let problem = match error {
        RemoteError::Unavailable | RemoteError::Cancelled => return Ok(()),
        RemoteError::SignIn => BackupProblem::SignIn,
        RemoteError::Full => BackupProblem::StorageFull,
        RemoteError::Failed => BackupProblem::Failed,
    };
    backup.update_state(|s| s.problem = Some(problem))
}

fn vault_dirs(root: &Path) -> Result<Vec<(VaultId, PathBuf)>> {
    let mut out = Vec::new();
    let entries = match fs::read_dir(root.join(VAULTS_DIR)) {
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(out),
        entries => entries?,
    };
    for entry in entries {
        let entry = entry?;
        if let Some(id) = entry
            .file_name()
            .to_str()
            .and_then(|n| VaultId::from_hex(n).ok())
        {
            out.push((id, entry.path()));
        }
    }
    Ok(out)
}

fn size_of(path: &Path) -> Result<Option<u64>> {
    match fs::metadata(path) {
        Ok(meta) => Ok(Some(meta.len())),
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => Ok(None),
        Err(e) => Err(e.into()),
    }
}
