import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// What the camera needs the user's permission for.
enum CameraPermission { camera, microphone, location }

enum Flash { off, auto, on }

/// Why the camera didn't do something.
enum CameraFailure {
  /// The user hasn't allowed it.
  denied,

  /// There is no camera, or another app has it.
  unavailable,

  /// The vault locked meanwhile.
  locked,

  /// Anything else, such as a full disk. Nothing was saved.
  failed,
}

/// Thrown when the camera fails. Says nothing about what was captured.
class CameraException implements Exception {
  const CameraException(this.reason);

  final CameraFailure reason;

  @override
  String toString() => 'CameraException(${reason.name})';
}

/// How to show the live picture.
@immutable
class CameraView {
  const CameraView({
    required this.textureId,
    required this.aspectRatio,
    this.quarterTurns = 0,
    this.mirror = false,
  });

  /// For Flutter's `Texture` widget.
  final int textureId;

  /// Width divided by height of the texture, before turning it.
  final double aspectRatio;

  /// Clockwise turns it needs to be upright.
  final int quarterTurns;

  /// Whether to flip it left to right after turning it.
  final bool mirror;
}

/// A camera whose photos and videos go straight into the open vault.
///
/// What it captures never enters Dart or storage unencrypted: Android hands
/// it to the Rust core in memory. Only the id of the new item comes back.
///
/// Methods throw [CameraException].
abstract interface class VaultCamera {
  /// Asks for a permission, unless it was given before. Returns whether the
  /// app has it.
  Future<bool> request(CameraPermission permission);

  /// Opens the app's page in Android's settings, for a permission that was
  /// refused for good.
  Future<void> openSettings();

  /// Starts the live picture, for photos or [video]. Replaces the one that
  /// was open. Unless [keepLocation], photos are saved without the place they
  /// were taken. Returns whether there is another camera to switch to.
  ///
  /// [onView] is called at once and when the phone is turned; [onFailed] if
  /// the camera stops working.
  Future<bool> open({
    required bool front,
    required bool video,
    required bool keepLocation,
    required void Function(CameraView) onView,
    required VoidCallback onFailed,
    String? albumId,
  });

  /// Turns the camera off. A running recording ends and is saved.
  Future<void> close();

  /// Takes a photo and returns its item id once it is in the vault.
  Future<String> takePhoto(Flash flash);

  /// Takes a photo of a document and returns its page id once it is in the
  /// unsaved scan, with the page found in it.
  Future<int> scanPage(Flash flash);

  /// Records until [stopRecording], and returns the item id once the video is
  /// in the vault. [onStarted] is called when it really starts.
  Future<String> record({required VoidCallback onStarted});

  /// Ends the recording. [record] then returns.
  Future<void> stopRecording();
}

/// [VaultCamera] on `VaultCamera.kt`, or `VaultCamera.swift` on iOS.
class PlatformVaultCamera implements VaultCamera {
  PlatformVaultCamera() {
    _channel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'view':
          if (_view(call.arguments) case final view?) _onView?.call(view);
        case 'failed':
          _onFailed?.call();
        case 'recording':
          _onStarted?.call();
      }
    });
  }

  static const _channel = MethodChannel('vaultberry/camera');

  void Function(CameraView)? _onView;
  VoidCallback? _onFailed;
  VoidCallback? _onStarted;

  @override
  Future<bool> request(CameraPermission permission) async =>
      await _invoke<bool>('request', permission.name) ?? false;

  @override
  Future<void> openSettings() => _invoke<void>('openSettings');

  @override
  Future<bool> open({
    required bool front,
    required bool video,
    required bool keepLocation,
    required void Function(CameraView) onView,
    required VoidCallback onFailed,
    String? albumId,
  }) async {
    _onView = onView;
    _onFailed = onFailed;
    final reply = await _invoke<Map<Object?, Object?>>('open', {
      'front': front,
      'video': video,
      'keepLocation': keepLocation,
      'albumId': albumId,
    });
    final view = _view(reply);
    if (view == null) throw const CameraException(CameraFailure.failed);
    onView(view);
    return reply?['canSwitch'] == true;
  }

  static CameraView? _view(Object? message) => switch (message) {
        {
          'texture': final int texture,
          'width': final int width,
          'height': final int height,
          'swapped': final bool swapped,
          'quarterTurns': final int quarterTurns,
          'mirror': final bool mirror,
        }
            when width > 0 && height > 0 =>
          CameraView(
            textureId: texture,
            aspectRatio: swapped ? height / width : width / height,
            quarterTurns: quarterTurns,
            mirror: mirror,
          ),
        _ => null,
      };

  @override
  Future<void> close() {
    _onView = null;
    _onFailed = null;
    return _invoke<void>('close');
  }

  @override
  Future<String> takePhoto(Flash flash) async =>
      _id(await _invoke<String>('takePhoto', {'flash': flash.name}));

  @override
  Future<int> scanPage(Flash flash) async =>
      await _invoke<int>('scanPage', {'flash': flash.name}) ??
      (throw const CameraException(CameraFailure.failed));

  @override
  Future<String> record({required VoidCallback onStarted}) async {
    _onStarted = onStarted;
    try {
      return _id(await _invoke<String>('record'));
    } finally {
      _onStarted = null;
    }
  }

  static String _id(String? reply) =>
      reply ?? (throw const CameraException(CameraFailure.failed));

  @override
  Future<void> stopRecording() => _invoke<void>('stopRecording');

  /// How many photos, videos and files this app has where other apps can see
  /// them. Only for the integration test.
  @visibleForTesting
  Future<int?> sharedMediaCount() => _invoke<int>('sharedMediaCount');

  static Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      // Not in tests, nor on a computer.
      throw const CameraException(CameraFailure.unavailable);
    } on PlatformException catch (e) {
      throw CameraException(
        CameraFailure.values.asNameMap()[e.code] ?? CameraFailure.failed,
      );
    }
  }
}

/// The camera. Tests override it with a fake.
final vaultCameraProvider = Provider<VaultCamera>(
  (ref) => PlatformVaultCamera(),
);
