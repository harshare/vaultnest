//! Bridge crate: thin wrappers that expose `vault_core` to Dart via
//! flutter_rust_bridge. Keep logic in `vault_core`; this crate only converts
//! types. `frb_generated.rs` is written by `flutter_rust_bridge_codegen
//! generate`; do not edit it by hand.

#[cfg(target_os = "android")]
mod android;
pub mod api;
mod documents;
#[cfg(any(target_os = "ios", test))]
mod ios;
mod panics;
mod platform;
mod recording;
mod safe_copy;
mod shared;
// Generated FFI glue needs `unsafe`; nothing else in this crate may use it.
#[allow(unsafe_code)]
mod frb_generated;
