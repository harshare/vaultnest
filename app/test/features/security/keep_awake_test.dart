import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  testWidgets('the screen stays on from the 24 words until they are confirmed',
      (
    tester,
  ) async {
    var screenOn = false;
    const channel = MethodChannel('vaultnest/security');
    final messenger = tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'keepScreenOn') screenOn = call.arguments as bool;
        return null;
      });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));

    final repository = FakeVaultRepository(hasVault: false);
    await pumpVaultApp(
      tester,
      repository,
      FakeBiometrics()..repository = repository,
    );
    await tapText(tester, 'Next');
    await tapText(tester, 'Next');
    await tapText(tester, 'Get started');
    await enter(tester, 'passphrase', '839201');
    await enter(tester, 'confirm', '839201');
    expect(screenOn, isFalse);
    await tapText(tester, 'Create vault');
    expect(screenOn, isTrue, reason: 'words shown');

    await tapText(tester, "I've written them down");
    expect(screenOn, isTrue, reason: 'checking words');
    await tapText(tester, 'Show the words again');
    expect(screenOn, isTrue, reason: 'words shown again');

    await tapText(tester, "I've written them down");
    await enter(tester, 'word0', 'word2');
    await enter(tester, 'word1', 'word9');
    await enter(tester, 'word2', 'word24');
    await tapText(tester, 'Continue');
    expect(screenOn, isFalse, reason: 'confirmed');
  });
}
