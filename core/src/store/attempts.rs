//! Wrong-passphrase counter and the escalating delay it causes.
//!
//! The counter is shared by every vault in the install, so it says nothing
//! about which vault someone was trying to open. It is stored unencrypted,
//! because it has to be readable while everything is locked:
//!
//! ```text
//! offset len  field
//! 0      4    magic "VNAT"
//! 4      1    version = 1
//! 5      4    failed attempts since the last unlock (u32, big-endian)
//! 9      8    time of the last failure, Unix seconds (i64, big-endian)
//! ```
//!
//! This slows down someone typing guesses into the app. It does nothing
//! against someone who copies the vault files, or who can change the
//! phone's clock or delete this file; Argon2id and the strength of the
//! passphrase are what count there.

use std::fs;
use std::path::PathBuf;

use super::fsutil;

const MAGIC: &[u8; 4] = b"VNAT";
const VERSION: u8 = 1;
const LEN: usize = 4 + 1 + 4 + 8;

/// Seconds to wait after this many consecutive failures.
fn delay_after(failures: u32) -> u32 {
    match failures {
        0..=4 => 0,
        5 => 30,
        6 => 60,
        7 => 5 * 60,
        8 => 15 * 60,
        _ => 60 * 60,
    }
}

/// Seconds left at `now` of the wait after `count` attempts, the latest at
/// `last`.
pub(super) fn remaining(count: u32, last: i64, now: i64) -> u32 {
    let elapsed = now.saturating_sub(last).max(0);
    delay_after(count).saturating_sub(u32::try_from(elapsed).unwrap_or(u32::MAX))
}

/// The counter, kept in memory and mirrored to a file. If the file cannot
/// be written (disk full), the in-memory copy still applies, so a storage
/// problem never keeps the owner out.
pub(super) struct Attempts {
    path: PathBuf,
    failures: u32,
    last_failure: i64,
}

impl Attempts {
    /// Reads the counter. A missing or malformed file counts as no failures.
    pub(super) fn load(path: PathBuf) -> Self {
        let (failures, last_failure) = fs::read(&path)
            .ok()
            .and_then(|bytes| parse(&bytes))
            .unwrap_or((0, 0));
        Self {
            path,
            failures,
            last_failure,
        }
    }

    /// Failed attempts since the last successful unlock.
    pub(super) fn failures(&self) -> u32 {
        self.failures
    }

    /// Seconds until the next attempt is allowed; 0 if it is allowed now.
    /// If the clock was set back, the wait is at most the full delay.
    pub(super) fn wait(&self, now: i64) -> u32 {
        remaining(self.failures, self.last_failure, now)
    }

    /// If the clock was set back past the last failure, restarts the wait
    /// from `now`, so it ends after one full delay instead of whenever the
    /// clock catches up.
    pub(super) fn reanchor(&mut self, now: i64) {
        if self.failures > 0 && now < self.last_failure {
            self.last_failure = now;
            self.save();
        }
    }

    /// Counts an attempt as failed. Called before the passphrase is
    /// checked, so killing the app mid-check does not give a free guess.
    pub(super) fn record_failure(&mut self, now: i64) {
        self.failures = self.failures.saturating_add(1);
        self.last_failure = now;
        self.save();
    }

    /// Puts back an earlier state, for an attempt that turned out not to be
    /// a wrong passphrase (for example a storage error).
    pub(super) fn restore(&mut self, failures: u32, last_failure: i64) {
        self.failures = failures;
        self.last_failure = last_failure;
        self.save();
    }

    pub(super) fn snapshot(&self) -> (u32, i64) {
        (self.failures, self.last_failure)
    }

    /// Resets the counter after a successful unlock.
    pub(super) fn clear(&mut self) {
        if self.failures != 0 {
            self.restore(0, 0);
        }
    }

    fn save(&self) {
        let mut out = Vec::with_capacity(LEN);
        out.extend_from_slice(MAGIC);
        out.push(VERSION);
        out.extend_from_slice(&self.failures.to_be_bytes());
        out.extend_from_slice(&self.last_failure.to_be_bytes());
        let _ = fsutil::write_atomic(&self.path, &out);
    }
}

fn parse(bytes: &[u8]) -> Option<(u32, i64)> {
    if bytes.len() != LEN || &bytes[..4] != MAGIC || bytes[4] != VERSION {
        return None;
    }
    let failures = u32::from_be_bytes(bytes[5..9].try_into().ok()?);
    let last_failure = i64::from_be_bytes(bytes[9..].try_into().ok()?);
    Some((failures, last_failure))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn new() -> (tempfile::TempDir, Attempts) {
        let dir = tempfile::tempdir().expect("tempdir");
        let attempts = Attempts::load(dir.path().join("attempts"));
        (dir, attempts)
    }

    #[test]
    fn delays_escalate_and_then_stay_at_an_hour() {
        let (_dir, mut a) = new();
        let waits: Vec<u32> = (0..11)
            .map(|_| {
                a.record_failure(1000);
                a.wait(1000)
            })
            .collect();
        assert_eq!(waits, [0, 0, 0, 0, 30, 60, 300, 900, 3600, 3600, 3600]);
        assert_eq!(a.wait(1000 + 3599), 1);
        assert_eq!(a.wait(1000 + 3600), 0);
        assert_eq!(a.wait(i64::MAX), 0);
    }

    #[test]
    fn survives_a_restart_and_clears() {
        let (dir, mut a) = new();
        for _ in 0..5 {
            a.record_failure(1000);
        }
        let path = dir.path().join("attempts");
        let mut again = Attempts::load(path.clone());
        assert_eq!(again.failures(), 5);
        assert_eq!(again.wait(1010), 20);
        again.clear();
        assert_eq!(Attempts::load(path).failures(), 0);
    }

    #[test]
    fn setting_the_clock_back_neither_skips_nor_extends_the_wait() {
        let (_dir, mut a) = new();
        for _ in 0..5 {
            a.record_failure(1_000_000);
        }
        assert_eq!(a.wait(10), 30);
        a.reanchor(10);
        assert_eq!(a.wait(10), 30);
        assert_eq!(a.wait(40), 0);
    }

    #[test]
    fn malformed_file_counts_as_none_and_a_stale_temp_file_is_harmless() {
        let (dir, _) = new();
        let path = dir.path().join("attempts");
        fs::write(&path, b"VNAT\x02garbage").expect("write");
        fs::write(dir.path().join("attempts.tmp"), b"cut short").expect("write");
        let mut a = Attempts::load(path.clone());
        assert_eq!(a.failures(), 0);
        a.record_failure(5);
        assert_eq!(Attempts::load(path).failures(), 1);
    }
}
