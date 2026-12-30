import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

/// Switches the app's icon and name on the home screen (`Disguise.kt`).
class Disguise {
  static const _channel = MethodChannel('vaultberry/security');

  /// Whether the app shows as a calculator, or null if this phone can't.
  Future<bool?> isOn() async {
    try {
      return await _channel.invokeMethod<bool>('isDisguised');
    } on MissingPluginException {
      return null; // iOS for now, tests
    } on PlatformException {
      return null;
    }
  }

  /// Changes it and closes the app, because Android ends an app whose icon
  /// goes away. Lock the vault first. Returns false if it failed.
  Future<bool> set({required bool on}) async {
    try {
      await _channel.invokeMethod<void>('setDisguised', on);
      return true;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }
}

/// Tests override it with a fake.
final disguiseProvider = Provider<Disguise>((ref) => Disguise());

/// [Disguise.isOn] when the app started. It can't change while the app runs.
/// `main` overrides it, so that the first frame is already right.
final disguisedProvider = Provider<bool?>((ref) => null);

/// Whether the locked app shows the calculator rather than the unlock screen.
final NotifierProvider<CalculatorCover, bool> calculatorCoverProvider =
    NotifierProvider<CalculatorCover, bool>(CalculatorCover.new);

class CalculatorCover extends Notifier<bool> {
  @override
  bool build() {
    // Back in place for the next lock.
    ref.listen(vaultControllerProvider, (previous, next) {
      if (next is VaultUnlocked) close();
    });
    return _disguised;
  }

  bool get _disguised => ref.read(disguisedProvider) ?? false;

  /// Shows the unlock screen, for what the calculator can't do: patterns,
  /// passphrases, biometrics and the recovery phrase.
  void open() => state = false;

  /// Shows the calculator again.
  void close() => state = _disguised;
}
