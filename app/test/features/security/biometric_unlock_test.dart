import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('vaultberry/security');
  final calls = <MethodCall>[];
  late Object? Function(MethodCall) reply;

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return reply(call);
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('maps availability', () async {
    final unlock = BiometricUnlock();
    for (final (value, expected) in [
      ('available', BiometricAvailability.available),
      ('none-enrolled', BiometricAvailability.noneEnrolled),
      ('unavailable', BiometricAvailability.unavailable),
      ('something-new', BiometricAvailability.unavailable),
    ]) {
      reply = (_) => value;
      expect(await unlock.availability(), expected);
    }
  });

  test('maps every prompt result and passes only prompt text', () async {
    final unlock = BiometricUnlock();
    for (final (value, expected) in [
      ('ok', BiometricResult.ok),
      ('cancelled', BiometricResult.cancelled),
      ('lockout', BiometricResult.lockout),
      ('invalidated', BiometricResult.invalidated),
      ('locked', BiometricResult.locked),
      ('not-enabled', BiometricResult.notEnabled),
      ('unavailable', BiometricResult.unavailable),
      ('failed', BiometricResult.failed),
      (null, BiometricResult.failed),
    ]) {
      reply = (_) => value;
      expect(
        await unlock.unlock(title: 'Unlock', cancel: 'Use passphrase'),
        expected,
      );
      expect(await unlock.enable(title: 'Turn on', cancel: 'Cancel'), expected);
    }
    expect(calls.first.method, 'unlock');
    expect(calls.first.arguments, {
      'title': 'Unlock',
      'cancel': 'Use passphrase',
    });
  });

  test('a platform error is a failure, not a crash', () async {
    reply = (_) => throw PlatformException(code: 'boom');
    final unlock = BiometricUnlock();
    expect(
      await unlock.unlock(title: 't', cancel: 'c'),
      BiometricResult.failed,
    );
    expect(await unlock.isEnabled(), isFalse);
  });

  test('without the platform side, biometrics are simply off', () async {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
    final unlock = BiometricUnlock();
    expect(await unlock.availability(), BiometricAvailability.unavailable);
    expect(await unlock.isEnabled(), isFalse);
    expect(await unlock.isFlagSecure(), isFalse);
  });

  test('disable and isFlagSecure call through', () async {
    reply = (call) => call.method == 'isFlagSecure' ? true : null;
    final unlock = BiometricUnlock();
    await unlock.disable();
    expect(await unlock.isFlagSecure(), isTrue);
    expect(calls.map((c) => c.method), ['disable', 'isFlagSecure']);
  });
}
