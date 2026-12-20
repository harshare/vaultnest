import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated_io.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/rust/frb_generated.dart';

import '../integration_test/vault_checks.dart';

/// The integration checks against the real Rust vault, run on the host.
/// Needs a host build of the bridge first:
///
///     cargo build --release --manifest-path rust/Cargo.toml
///
/// Skipped when that library is missing, so `flutter test` still works
/// without Rust installed. CI builds it.
void main() {
  final library = File(
    'rust/target/release/${switch (Platform.operatingSystem) {
      'macos' => 'libvault_bridge.dylib',
      'windows' => 'vault_bridge.dll',
      _ => 'libvault_bridge.so',
    }}',
  );
  final skip = library.existsSync()
      ? null
      : 'host build of vault_bridge not found at ${library.path}';

  group('real vault on host', skip: skip, () {
    setUpAll(
      () => RustLib.init(externalLibrary: ExternalLibrary.open(library.path)),
    );
    vaultChecks();
  });
}
