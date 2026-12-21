import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  test(
    'FLAG_SECURE is set on the main window',
    () async {
      expect(await BiometricUnlock().isFlagSecure(), isTrue);
    },
    skip: !Platform.isAndroid,
  );
}
