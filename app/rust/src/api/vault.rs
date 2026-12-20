//! Vault API surface for Dart. Never return or log key material or plaintext
//! file names from here.

/// Called once by the generated Dart `RustLib.init()`.
#[flutter_rust_bridge::frb(init)]
pub fn init_app() {
    flutter_rust_bridge::setup_default_user_utils();
}

/// Version of `vault_core`, for the diagnostics screen.
#[flutter_rust_bridge::frb(sync)]
pub fn core_version() -> String {
    vault_core::VERSION.to_string()
}
