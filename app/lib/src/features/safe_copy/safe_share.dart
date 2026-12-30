import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Thrown when a copy couldn't be shared.
class ShareException implements Exception {
  const ShareException();

  @override
  String toString() => 'ShareException';
}

/// Hands a finished copy of a document (`VaultRepository.startSafeCopy`) to
/// another app. Its content doesn't pass through Dart.
abstract interface class SafeShare {
  /// Opens the phone's share sheet, as a PDF or, for a single page, as a
  /// picture. Choosing an app there leaves this one, which locks the vault.
  Future<void> share(int copy, {required bool asPdf});
}

/// [SafeShare] on `SafeCopy.kt`.
class PlatformSafeShare implements SafeShare {
  const PlatformSafeShare();

  static const _channel = MethodChannel('vaultberry/share');

  @override
  Future<void> share(int copy, {required bool asPdf}) async {
    try {
      await _channel.invokeMethod<void>('share', {'copy': copy, 'pdf': asPdf});
    } on PlatformException {
      throw const ShareException();
    } on MissingPluginException {
      throw const ShareException();
    }
  }
}

final safeShareProvider = Provider<SafeShare>(
  (ref) => const PlatformSafeShare(),
);
