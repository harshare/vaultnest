//! Where Rust last panicked, for crash reports (`Crashes.kt`).
//!
//! Never what the panic said: that can quote what was being worked on. Only
//! the line, and a hash of the source file's path. The hash is there because
//! the report is shown on screen, and a name such as `decoy.rs` would tell
//! someone looking on that there is more to find. The source is public, so
//! `app/tool/find_panic.dart` can turn it back into the file.

use std::panic::PanicHookInfo;
use std::sync::atomic::{AtomicU64, Ordering};

/// The hash in the upper half, the line in the lower. 0 is none.
static LAST: AtomicU64 = AtomicU64::new(0);

/// The panic hook. Prints nothing.
pub(crate) fn note(info: &PanicHookInfo<'_>) {
    if let Some(at) = info.location() {
        LAST.store(pack(at.file(), at.line()), Ordering::Relaxed);
    }
}

/// The last panic since this was last called, or 0.
#[cfg_attr(not(target_os = "android"), allow(dead_code))]
pub(crate) fn take() -> u64 {
    LAST.swap(0, Ordering::Relaxed)
}

fn pack(file: &str, line: u32) -> u64 {
    (u64::from(hash(in_crate(file))) << 32) | u64::from(line)
}

/// From the crate's directory on, such as `core/src/kdf.rs`: what comes before
/// depends on the computer that built the app.
fn in_crate(file: &str) -> &str {
    let Some(src) = file.rfind("/src/") else {
        return file;
    };
    let start = file.get(..src).and_then(|dir| dir.rfind('/'));
    start.and_then(|i| file.get(i + 1..)).unwrap_or(file)
}

/// FNV-1a. It only shortens the path; nothing depends on it being secure.
fn hash(text: &str) -> u32 {
    text.bytes().fold(0x811c_9dc5, |hash, byte| {
        (hash ^ u32::from(byte)).wrapping_mul(0x0100_0193)
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn the_path_does_not_depend_on_the_computer() {
        for path in [
            "/home/someone/vaultnest/core/src/store/mod.rs",
            "/build/core/src/store/mod.rs",
            "core/src/store/mod.rs",
        ] {
            assert_eq!(in_crate(path), "core/src/store/mod.rs");
        }
        assert_eq!(
            in_crate("/home/a/.cargo/registry/src/index/zip-1.2.3/src/read.rs"),
            "zip-1.2.3/src/read.rs"
        );
        assert_eq!(in_crate("src/lib.rs"), "src/lib.rs");
    }

    #[test]
    fn packs_a_known_hash_and_the_line() {
        // The same example is in app/test/tool/find_panic_test.dart.
        assert_eq!(hash(""), 0x811c_9dc5);
        assert_eq!(hash("a"), 0xe40c_292c);
        assert_eq!(pack("/x/a/src/b.rs", 7) & 0xffff_ffff, 7);
        assert_eq!(pack("/x/a/src/b.rs", 7), pack("/y/z/a/src/b.rs", 7));
    }
}
