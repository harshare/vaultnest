//! File helpers: atomic writes, fixed timestamps and best-effort secure
//! deletion.

use std::fs::{self, File, OpenOptions};
use std::io::{Seek, SeekFrom, Write};
use std::path::{Path, PathBuf};
use std::time::{Duration, SystemTime};

use crate::aead::random_array;
use crate::error::Result;

/// Suffix of files being written. Leftovers are removed on unlock.
pub(crate) const TMP_SUFFIX: &str = ".tmp";

/// Every file we write gets this modification time (2000-01-01 UTC), so
/// file timestamps do not reveal when items were added. Directory
/// timestamps still change; that is a known leak (see the threat model).
fn fixed_time() -> SystemTime {
    SystemTime::UNIX_EPOCH + Duration::from_secs(946_684_800)
}

/// Path for a temporary sibling of `path`.
pub(crate) fn tmp_path(path: &Path) -> PathBuf {
    let mut name = path.file_name().unwrap_or_default().to_os_string();
    name.push(TMP_SUFFIX);
    path.with_file_name(name)
}

/// Opens a new temporary file next to `path` for writing.
pub(crate) fn create_tmp(path: &Path) -> Result<(File, PathBuf)> {
    let tmp = tmp_path(path);
    let file = OpenOptions::new().write(true).create_new(true).open(&tmp)?;
    Ok((file, tmp))
}

/// Flushes `file`, stamps the fixed time and renames `tmp` over `path`.
pub(crate) fn commit_tmp(file: File, tmp: &Path, path: &Path) -> Result<()> {
    file.sync_all()?;
    // Best effort: not every filesystem supports setting times.
    let _ = file.set_modified(fixed_time());
    drop(file);
    fs::rename(tmp, path)?;
    sync_dir(path.parent().unwrap_or(Path::new(".")));
    Ok(())
}

/// Writes `bytes` to `path` atomically (temp file, fsync, rename). A temp
/// file left by an interrupted write is replaced.
pub(crate) fn write_atomic(path: &Path, bytes: &[u8]) -> Result<()> {
    match fs::remove_file(tmp_path(path)) {
        Err(e) if e.kind() != std::io::ErrorKind::NotFound => return Err(e.into()),
        _ => {}
    }
    let (mut file, tmp) = create_tmp(path)?;
    if let Err(e) = file.write_all(bytes) {
        drop(file);
        let _ = fs::remove_file(&tmp);
        return Err(e.into());
    }
    commit_tmp(file, &tmp, path)
}

/// Overwrites a file with random bytes, syncs, then deletes it.
///
/// It is renamed to a temporary name first. So under its own name a file is
/// either intact or gone, never half overwritten, which a backup running
/// meanwhile relies on; and what a crash leaves is removed on unlock.
///
/// On flash storage with wear levelling and file-based encryption the old
/// blocks may survive anyway, so this is best effort. The real protection
/// is that every blob is ciphertext under keys that require the vault secret.
pub(crate) fn secure_delete(path: &Path) -> Result<()> {
    let doomed = tmp_path(path);
    let path = match fs::rename(path, &doomed) {
        Ok(()) => doomed.as_path(),
        Err(_) => path,
    };
    match overwrite(path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => return Ok(()),
        Err(_) => {} // still try to remove it
    }
    match fs::remove_file(path) {
        Ok(()) => {}
        Err(e) if e.kind() == std::io::ErrorKind::NotFound => {}
        Err(e) => return Err(e.into()),
    }
    sync_dir(path.parent().unwrap_or(Path::new(".")));
    Ok(())
}

fn overwrite(path: &Path) -> std::io::Result<()> {
    let mut file = OpenOptions::new().write(true).open(path)?;
    let len = file.metadata()?.len();
    file.seek(SeekFrom::Start(0))?;
    let mut remaining = len;
    while remaining > 0 {
        let block = random_array::<4096>();
        let n = remaining.min(block.len() as u64) as usize;
        file.write_all(&block[..n])?;
        remaining -= n as u64;
    }
    file.sync_all()
}

fn sync_dir(dir: &Path) {
    // Directory fsync is not supported everywhere; ignore failures.
    if let Ok(d) = File::open(dir) {
        let _ = d.sync_all();
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn write_atomic_then_secure_delete() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("record");
        write_atomic(&path, b"sealed bytes").expect("write");
        assert_eq!(fs::read(&path).expect("read"), b"sealed bytes");
        assert!(!tmp_path(&path).exists());
        assert_eq!(
            fs::metadata(&path)
                .expect("meta")
                .modified()
                .expect("mtime"),
            fixed_time()
        );

        secure_delete(&path).expect("delete");
        assert!(!path.exists());
        // Deleting a missing file is fine.
        secure_delete(&path).expect("delete again");
    }

    #[test]
    fn write_atomic_replaces_existing() {
        let dir = tempfile::tempdir().expect("tempdir");
        let path = dir.path().join("record");
        write_atomic(&path, b"one").expect("write");
        fs::write(tmp_path(&path), b"interrupted").expect("stale temp file");
        write_atomic(&path, b"two").expect("write");
        assert_eq!(fs::read(&path).expect("read"), b"two");
    }
}
