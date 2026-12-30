import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Whether this device can use biometric unlock.
enum BiometricAvailability { available, noneEnrolled, unavailable }

/// Outcome of a biometric prompt.
enum BiometricResult {
  ok,
  cancelled,
  lockout,

  /// A new biometric was enrolled on the device, so the Keystore key was
  /// destroyed and biometric unlock is now off. Use the passphrase.
  invalidated,

  /// The vault locked before enrolment finished.
  locked,
  notEnabled,
  unavailable,
  failed,
}

/// Opt-in biometric unlock backed by the Android Keystore (threat model R4).
///
/// The platform key never enters Dart: Kotlin unwraps it after the
/// biometric prompt and hands it to Rust over JNI. This class only sees
/// status strings. Callers refresh the vault state from Rust afterwards.
class BiometricUnlock {
  BiometricUnlock([MethodChannel? channel])
      : _channel = channel ?? const MethodChannel('vaultberry/security');

  final MethodChannel _channel;

  Future<BiometricAvailability> availability() async {
    final value = await _invoke<String>('availability');
    return switch (value) {
      'available' => BiometricAvailability.available,
      'none-enrolled' => BiometricAvailability.noneEnrolled,
      _ => BiometricAvailability.unavailable,
    };
  }

  /// Whether a wrapped key and its Keystore key exist on this device.
  Future<bool> isEnabled() async => await _invoke<bool>('isEnabled') ?? false;

  /// Enrols the unlocked vault. Shows the biometric prompt.
  Future<BiometricResult> enable({
    required String title,
    required String cancel,
  }) =>
      _prompt('enable', title, cancel);

  /// Unlocks the vault with a biometric. Shows the biometric prompt.
  Future<BiometricResult> unlock({
    required String title,
    required String cancel,
  }) =>
      _prompt('unlock', title, cancel);

  /// Deletes the Keystore key and wrapped key. The caller also removes the
  /// vault's platform slot in Rust while it is unlocked.
  Future<void> disable() => _invoke<void>('disable');

  /// Whether `FLAG_SECURE` is set on the window (for diagnostics and tests).
  Future<bool> isFlagSecure() async =>
      await _invoke<bool>('isFlagSecure') ?? false;

  Future<BiometricResult> _prompt(
    String method,
    String title,
    String cancel,
  ) async {
    final value = await _invoke<String>(method, {
      'title': title,
      'cancel': cancel,
    });
    return switch (value) {
      'ok' => BiometricResult.ok,
      'cancelled' => BiometricResult.cancelled,
      'lockout' => BiometricResult.lockout,
      'invalidated' => BiometricResult.invalidated,
      'locked' => BiometricResult.locked,
      'not-enabled' => BiometricResult.notEnabled,
      'unavailable' => BiometricResult.unavailable,
      _ => BiometricResult.failed,
    };
  }

  Future<T?> _invoke<T>(String method, [Object? args]) async {
    try {
      return await _channel.invokeMethod<T>(method, args);
    } on MissingPluginException {
      // Platforms without the channel (iOS for now, tests, desktop).
      return null;
    } on PlatformException {
      return null;
    }
  }
}

final biometricUnlockProvider = Provider<BiometricUnlock>(
  (ref) => BiometricUnlock(),
);
