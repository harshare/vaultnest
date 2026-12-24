//! The store's side of backup: writing the sealed head while the vault is
//! open, and putting a restored vault in place. See [`crate::backup`].

use std::fs;

use super::model::{BlobId, Record};
use super::{now, RecordRef, Session, VaultStore, BLOBS_DIR, RECORDS_DIR, VAULTS_DIR};
use crate::backup::files::{BackupDir, BackupProblem, BlobEntry, HeadName, Plan, State};
use crate::backup::head::{seal_head, Manifest};
use crate::backup::{restore_dir, restore_open, BackupStatus, OpenedBackup, RestoreSecret};
use crate::error::{CoreError, Result};
use crate::store::model::VaultId;

impl VaultStore {
    /// Turns backup on for the open vault, or changes whether it needs
    /// Wi-Fi. The first upload happens in the next
    /// [`run`](crate::backup::run).
    pub fn enable_backup(&mut self, wifi_only: bool) -> Result<()> {
        let session = self.session_mut()?;
        let backup = BackupDir::of(&session.dir);
        match backup.state()? {
            None => {
                backup.write_state(&State::new(wifi_only))?;
                backup.mark_changed()?;
            }
            Some(_) => backup.update_state(|s| {
                s.wifi_only = wifi_only;
                s.deleting = false;
            })?,
        }
        session.prepare_backup()
    }

    /// Turns backup off for the open vault. The next
    /// [`run`](crate::backup::run) deletes what is stored.
    pub fn disable_backup(&mut self) -> Result<()> {
        BackupDir::of(&self.session()?.dir).update_state(|s| {
            s.deleting = true;
            s.problem = None;
        })
    }

    /// Whether the open vault's PIN, pattern or passphrase should open its
    /// backup, besides the recovery phrase. Off unless the user turned it
    /// on: a short PIN can be guessed by whoever gets hold of the backup.
    ///
    /// Turning it on takes the current passphrase, checked like in
    /// [`VaultStore::verify_passphrase`]: the backup must open without this
    /// device's key, so it needs a slot of its own.
    pub fn allow_backup_passphrase(&mut self, passphrase: &[u8]) -> Result<()> {
        self.verify_passphrase(passphrase)?;
        let session = self.session_mut()?;
        session.change_allowed = false;
        let slot = session
            .header
            .portable_slot(&session.master_key, passphrase)?;
        session.change_settings(|s| {
            s.backup_passphrase = true;
            s.backup_slot = Some(slot);
        })?;
        session.prepare_backup()
    }

    /// Settings as they were before the backup's slot was kept in them.
    #[cfg(test)]
    pub(crate) fn forget_backup_slot(&mut self) {
        let session = self.session_mut().expect("open");
        session
            .change_settings(|s| s.backup_slot = None)
            .expect("write");
    }

    /// Turns that off.
    pub fn forbid_backup_passphrase(&mut self) -> Result<()> {
        let session = self.session_mut()?;
        session.change_settings(|s| {
            s.backup_passphrase = false;
            s.backup_slot = None;
        })?;
        session.prepare_backup()
    }

    /// The open vault's backup, or `None` if it is off.
    pub fn backup_status(&self) -> Result<Option<BackupStatus>> {
        let session = self.session()?;
        let backup = BackupDir::of(&session.dir);
        let Some(state) = backup.state()? else {
            return Ok(None);
        };
        let planned = backup.plan()?.map(|p| p.head);
        Ok(Some(BackupStatus {
            wifi_only: state.wifi_only,
            passphrase_opens: session.settings.backup_passphrase,
            last_backup: state.last_backup,
            last_checked: state.last_checked,
            size: state.size,
            pending: backup.is_changed() || planned != state.head,
            deleting: state.deleting,
            problem: state.problem,
        }))
    }

    /// Forgets a [`BackupProblem::RolledBack`] warning the user has seen.
    pub fn dismiss_backup_warning(&mut self) -> Result<()> {
        BackupDir::of(&self.session()?.dir).update_state(|s| {
            if s.problem == Some(BackupProblem::RolledBack) {
                s.problem = None;
            }
        })
    }

    /// After [`BackupProblem::OtherPhone`]: lets this phone's vault replace
    /// what the other one stored.
    pub fn take_over_backup(&mut self) -> Result<()> {
        let session = self.session_mut()?;
        let backup = BackupDir::of(&session.dir);
        backup.update_state(|s| {
            if let Some(other) = s.other_head.take() {
                s.head = Some(other);
            }
            s.problem = None;
        })?;
        backup.mark_changed()?;
        session.prepare_backup()
    }

    /// Seals the open vault's metadata for the next backup, if it changed.
    /// [`VaultStore::lock`] does this too.
    pub fn prepare_backup(&mut self) -> Result<()> {
        self.session_mut()?.prepare_backup()
    }

    /// Second step of a restore: finds the fetched backup that `secret`
    /// opens. Fails with [`CoreError::Decrypt`] if there is none, and with
    /// [`CoreError::AlreadyRestored`] if that vault is on this phone.
    pub fn open_backup(&self, secret: RestoreSecret<'_>) -> Result<OpenedBackup> {
        if matches!(secret, RestoreSecret::Passphrase(p) if p.is_empty()) {
            return Err(CoreError::EmptyPassphrase);
        }
        let opened = restore_open(&self.root, secret)?;
        if self.vault_dir(opened.name.vault).exists() {
            return Err(CoreError::AlreadyRestored);
        }
        if let RestoreSecret::Passphrase(p) = secret {
            self.check_passphrase_unused(p, None)?;
        }
        Ok(opened)
    }

    /// Last step of a restore: puts the downloaded vault in place and opens
    /// it. Backup stays on for it. Items that couldn't be downloaded make
    /// this fail with [`CoreError::Decrypt`], unless `without_damaged`
    /// leaves them out.
    pub fn finish_restore(
        &mut self,
        opened: OpenedBackup,
        without_damaged: bool,
        wifi_only: bool,
    ) -> Result<VaultId> {
        let OpenedBackup {
            name,
            header,
            master_key,
            manifest,
            by_recovery,
            dir,
            damaged,
        } = opened;
        // Not downloaded yet.
        let damaged = damaged.ok_or(CoreError::InvalidInput)?;
        let vault = name.vault;
        let target = self.vault_dir(vault);
        if target.exists() {
            return Err(CoreError::AlreadyRestored);
        }
        let backed_up_at = manifest.created_at;

        let mut session = Session::empty(vault, dir.clone(), header, master_key, by_recovery);
        let records = dir.join(RECORDS_DIR);
        if records.exists() {
            fs::remove_dir_all(&records)?; // an attempt that stopped here
        }
        fs::create_dir_all(&records)?;
        fs::create_dir_all(dir.join(BLOBS_DIR))?;
        for record in manifest.records {
            match record {
                Record::Item(mut meta) => {
                    if damaged.contains(&meta.content_blob) {
                        if !without_damaged {
                            return Err(CoreError::Decrypt);
                        }
                        continue;
                    }
                    if meta.thumbnail_blob.is_some_and(|b| damaged.contains(&b)) {
                        meta.thumbnail_blob = None;
                        meta.thumbnail_size = None;
                    }
                    if meta.pages.iter().any(|p| damaged.contains(&p.blob)) {
                        if !without_damaged {
                            return Err(CoreError::Decrypt);
                        }
                        // The document itself is fine, so keep it.
                        meta.pages.retain(|p| !damaged.contains(&p.blob));
                    }
                    session.write_record(meta.id.as_bytes(), &RecordRef::Item(&meta))?;
                }
                Record::Album(album) => {
                    session.write_record(album.id.as_bytes(), &RecordRef::Album(&album))?;
                }
                Record::Settings(settings) => {
                    session.settings = settings;
                    // Typing all 24 words proves they were written down.
                    session.settings.recovery_confirmed |= by_recovery;
                }
            }
        }
        session.write_settings()?;
        let backup = BackupDir::of(&dir);
        backup.write_state(&State {
            head: Some(name.to_name()),
            last_backup: Some(backed_up_at),
            size: manifest.blobs.iter().map(|b| b.size).sum(),
            ..State::new(wifi_only)
        })?;
        backup.mark_changed()?;
        session.write_header(&session.header)?;

        fs::create_dir_all(self.root.join(VAULTS_DIR))?;
        fs::rename(&dir, &target)?;
        let Session {
            header, master_key, ..
        } = session;
        self.lock();
        let mut session = Session::load(vault, target, header, master_key)?;
        session.change_allowed = by_recovery;
        self.open_session(session);
        // The other backups' heads. Best effort: they are ciphertext.
        self.discard_restore();
        Ok(vault)
    }

    /// Deletes what an unfinished restore downloaded.
    pub fn discard_restore(&self) {
        let _ = fs::remove_dir_all(restore_dir(&self.root));
    }
}

impl Session {
    /// Writes a new head if the vault changed since the last one. Does
    /// nothing if backup is off.
    pub(super) fn prepare_backup(&self) -> Result<()> {
        let backup = BackupDir::of(&self.dir);
        let Some(state) = backup.state()?.filter(|s| !s.deleting) else {
            return Ok(());
        };
        let previous = backup.plan()?;
        if previous.is_some() && !backup.is_changed() {
            return Ok(());
        }
        if self.skipped_records > 0 {
            // A head without those records would make the next run delete
            // the only good copy of their content.
            return self.backup_damaged(&backup);
        }
        let mut blobs = Vec::new();
        for meta in self.items.values() {
            for id in meta.blobs() {
                let Ok(size) = self.blob_len(id) else {
                    return self.backup_damaged(&backup);
                };
                blobs.push(BlobEntry { id, size });
            }
        }
        let mut records: Vec<RecordRef<'_>> = vec![RecordRef::Settings(&self.settings)];
        records.extend(self.items.values().map(RecordRef::Item));
        records.extend(self.albums.values().map(RecordRef::Album));

        let last = [state.head, previous.map(|p| p.head)]
            .iter()
            .flatten()
            .filter_map(|name| HeadName::parse(name))
            .map(|name| name.generation)
            .max()
            .unwrap_or(0);
        let name = HeadName::new(self.vault_id, last + 1);
        let header = self.header.for_backup(self.backup_slot().as_deref())?;
        let manifest = Manifest::new(now(), blobs, records);
        let head = seal_head(name, &header, &self.master_key, &manifest)?;
        let plan = Plan {
            head: name.to_name(),
            created_at: manifest.created_at,
            blobs: manifest.blobs,
        };
        backup.write_plan(&plan, &head)
    }

    /// The passphrase slot for the backup, if the user allows it.
    fn backup_slot(&self) -> Option<Vec<u8>> {
        let settings = &self.settings;
        settings
            .backup_passphrase
            .then(|| settings.backup_slot.clone())?
            .or_else(|| self.header.own_portable_slot())
    }

    fn backup_damaged(&self, backup: &BackupDir) -> Result<()> {
        backup.update_state(|s| s.problem = Some(BackupProblem::Damaged))?;
        Err(CoreError::BackupDamaged)
    }

    fn blob_len(&self, blob: BlobId) -> Result<u64> {
        Ok(fs::metadata(self.blob_path(blob))?.len())
    }
}
