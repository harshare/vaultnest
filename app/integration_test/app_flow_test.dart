import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/vault/load_rust.dart';

import 'app_flow_checks.dart';

/// Runs on a device or emulator: `flutter test integration_test`.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRust);
  appFlowChecks();
}
