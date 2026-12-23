import 'package:vault/src/features/security/biometric_unlock.dart';

import 'fake_vault_repository.dart';

/// Plays the Kotlin side: on success it enrols or unlocks in [repository],
/// as the JNI call into Rust would.
class FakeBiometrics extends BiometricUnlock {
  FakeBiometrics({
    this.availabilityValue = BiometricAvailability.available,
    this.enabled = false,
  });

  late FakeVaultRepository repository;

  BiometricAvailability availabilityValue;
  bool enabled;
  BiometricResult nextResult = BiometricResult.ok;
  final calls = <String>[];

  @override
  Future<BiometricAvailability> availability() async => availabilityValue;

  @override
  Future<bool> isEnabled() async => enabled;

  @override
  Future<BiometricResult> enable({
    required String title,
    required String cancel,
  }) async {
    calls.add('enable');
    if (nextResult != BiometricResult.ok) return nextResult;
    enabled = repository.enrollPlatformKey();
    return enabled ? BiometricResult.ok : BiometricResult.failed;
  }

  @override
  Future<BiometricResult> unlock({
    required String title,
    required String cancel,
  }) async {
    calls.add('unlock');
    if (nextResult == BiometricResult.invalidated) enabled = false;
    if (nextResult == BiometricResult.ok) repository.unlockNatively();
    return nextResult;
  }

  @override
  Future<void> disable() async {
    calls.add('disable');
    enabled = false;
  }
}
