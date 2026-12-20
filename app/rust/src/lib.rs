//! Bridge crate: thin wrappers that expose `vault_core` to Dart via
//! flutter_rust_bridge. Keep logic in `vault_core`; this crate only converts
//! types. Running `flutter_rust_bridge_codegen generate` adds
//! `mod frb_generated;` here.

pub mod api;
