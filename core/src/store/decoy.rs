//! The decoy: a second vault that the user can open under pressure.
//!
//! It is an ordinary vault, made by [`VaultStore::create_vault`]'s own code,
//! with its own keys and files. The only link is its id in the sealed
//! settings of the vault it was made from. Nothing in the decoy, or readable
//! without the first vault's key, says that it is one. The decoy offers the
//! same functions, so making a decoy from inside a decoy works too.

use std::fs;

use super::model::VaultId;
use super::{fsutil, VaultStore, BLOBS_DIR, HEADER_FILE, RECORDS_DIR};
use crate::backup::files::BackupDir;
use crate::error::{CoreError, Result};
use crate::kdf::KdfParams;
use crate::recovery::RecoveryPhrase;

impl VaultStore {
    /// Creates a decoy for the open vault, which stays open, and returns the
    /// decoy's own recovery phrase. It counts as confirmed, because asking
    /// about it when the decoy is opened would give the decoy away.
    ///
    /// Like [`VaultStore::change_passphrase`], it is allowed once after
    /// [`VaultStore::verify_passphrase`], causes the same delays, and fails
    /// with [`CoreError::PassphraseInUse`] if the passphrase opens any vault.
    /// Fails with [`CoreError::InvalidInput`] if there is a decoy already.
    ///
    /// Biometric unlock is removed from the open vault: the unlock screen
    /// offers it for the whole install, so inside the decoy it would be plain
    /// that it opens something else. It can be turned on in the decoy.
    ///
    /// For the same reason, reminders and the widget are turned off: they
    /// would be about documents that the decoy doesn't have.
    pub fn create_decoy(&mut self, passphrase: &[u8], params: KdfParams) -> Result<RecoveryPhrase> {
        if passphrase.is_empty() {
            return Err(CoreError::EmptyPassphrase);
        }
        params.validate()?;
        if self.has_decoy()? {
            return Err(CoreError::InvalidInput);
        }
        if !self.session()?.change_allowed {
            return Err(CoreError::NotVerified);
        }
        self.check_passphrase_unused(passphrase, None)?;
        let decoy = VaultId::random();
        let session = self.session_mut()?;
        if session.header.has_platform_key() {
            session.update_header(|header, _| {
                header.remove_platform_key();
                Ok(())
            })?;
        }
        // First the link. If we stop before the vault exists, there is no
        // decoy; the other way round there would be one nobody can remove.
        session.change_settings(|s| {
            s.decoy = Some(decoy);
            s.expiry.turn_off();
        })?;
        session.spend_change();
        let created = self.write_new_vault(decoy, passphrase, params, true)?;
        Ok(created.recovery_phrase)
    }

    /// Whether the open vault has a decoy. Says nothing about being one.
    pub fn has_decoy(&self) -> Result<bool> {
        // The id also comes back with a restored backup, without the decoy.
        Ok(self
            .session()?
            .settings
            .decoy
            .is_some_and(|id| self.vault_dir(id).exists()))
    }

    /// Deletes the open vault's decoy and everything in it. If it was backed
    /// up, the next [`run`](crate::backup::run) deletes the backup.
    /// Does nothing if there is no decoy.
    pub fn remove_decoy(&mut self) -> Result<()> {
        let Some(decoy) = self.session()?.settings.decoy else {
            return Ok(());
        };
        let dir = self.vault_dir(decoy);
        if dir.exists() {
            // Without the key slots nothing else can be decrypted, so only
            // they are overwritten. That keeps this quick.
            fsutil::secure_delete(&dir.join(HEADER_FILE))?;
            let backup = BackupDir::of(&dir);
            backup.update_state(|s| {
                s.deleting = true;
                s.problem = None;
            })?;
            for part in [RECORDS_DIR, BLOBS_DIR] {
                match fs::remove_dir_all(dir.join(part)) {
                    Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
                    _ => {}
                }
            }
            if backup.state()?.is_none() {
                fs::remove_dir_all(&dir)?;
            }
        }
        self.session_mut()?.change_settings(|s| s.decoy = None)
    }
}
