import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/rust/frb_generated.dart';

import 'vault_checks.dart';

/// Runs on a device or emulator: `flutter test integration_test`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(RustLib.init);

  test('Dart can call into vault_core through the bridge', () {
    expect(coreVersion(), isNotEmpty);
  });

  vaultChecks();
}
