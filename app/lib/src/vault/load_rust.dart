import 'dart:io';

import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart';
import 'package:vault/src/rust/frb_generated.dart';

/// Loads the Rust library. Call it once, before anything uses the vault.
///
/// On iOS the library is in a framework named after the Flutter plugin that
/// builds it, not after the crate, so the bridge can't find it by itself.
/// Swift uses the same copy, and so the same open vault.
Future<void> loadRust() => RustLib.init(
      externalLibrary: Platform.isIOS
          ? ExternalLibrary.open('rust_lib_vault.framework/rust_lib_vault')
          : null,
    );
