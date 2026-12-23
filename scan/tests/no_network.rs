//! Scanning and reading documents must never touch the network. This fails if
//! a networking crate becomes a dependency of this crate or of the whole Rust
//! part of the app, or if this crate opens a connection itself.
//!
//! `app/test/no_network_test.dart` checks the Dart and Kotlin side.

use std::fs;
use std::path::Path;

/// Crates that open connections, or that others use to do so.
const NETWORKING: &[&str] = &[
    "async-std",
    "attohttpc",
    "curl",
    "curl-sys",
    "h2",
    "hf-hub",
    "hickory-resolver",
    "hyper",
    "isahc",
    "minreq",
    "mio",
    "native-tls",
    "openssl",
    "quinn",
    "reqwest",
    "rustls",
    "sentry",
    "socket2",
    "surf",
    "tungstenite",
    "ureq",
];

fn read(path: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR")).join(path);
    fs::read_to_string(&path).unwrap_or_else(|_| panic!("{} is missing", path.display()))
}

#[test]
fn no_networking_crate_is_a_dependency() {
    for lock in ["Cargo.lock", "../app/rust/Cargo.lock"] {
        let lock_file = read(lock);
        let crates: Vec<&str> = lock_file
            .lines()
            .filter_map(|line| line.strip_prefix("name = \"")?.strip_suffix('"'))
            .collect();
        assert!(crates.contains(&"image"), "{lock} wasn't understood");
        for name in NETWORKING {
            assert!(!crates.contains(name), "{lock} has {name}");
        }
    }
}

#[test]
fn this_crate_opens_no_connections_or_files() {
    let source = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = 0;
    let mut paths = vec![source];
    while let Some(path) = paths.pop() {
        if path.is_dir() {
            let entries = fs::read_dir(path).expect("directory");
            paths.extend(entries.map(|e| e.expect("entry").path()));
            continue;
        }
        let text = fs::read_to_string(path).expect("source");
        for forbidden in [
            "std::net",
            "std::fs",
            "std::process",
            "TcpStream",
            "UdpSocket",
        ] {
            assert!(!text.contains(forbidden), "{forbidden}");
        }
        files += 1;
    }
    assert!(files > 10);
}
