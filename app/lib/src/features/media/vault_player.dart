import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/rust/api/vault.dart';

/// Plays vault videos without writing a decrypted file.
// An interface with one method, so tests can swap in a fake.
abstract interface class VaultPlayer {
  /// Opens a video, paused at the start. Throws [VideoException].
  Future<OpenVideo> open(VaultItem video);
}

/// Thrown when a video can't be played. Says nothing about the video.
class VideoException implements Exception {
  const VideoException();
}

/// How an open video stopped by itself.
enum VideoEnd { completed, failed }

/// A video that is ready to play. Call [close] when done with it.
abstract class OpenVideo {
  /// For Flutter's `Texture` widget.
  int get textureId;

  /// Width divided by height, as it should be shown.
  double get aspectRatio;

  /// Clockwise turns the texture still needs to be upright.
  int get quarterTurns;

  Duration get duration;

  /// Set when it reaches its end or fails; cleared by [play] and [seek].
  ValueListenable<VideoEnd?> get ended;

  Future<void> play();
  Future<void> pause();
  Future<void> seek(Duration position);
  Future<Duration> position();
  Future<void> close();
}

/// [VaultPlayer] on `VaultPlayer.kt`: Android's own player, fed by the Rust
/// core, which decrypts the ranges it asks for in memory.
class PlatformVaultPlayer implements VaultPlayer {
  PlatformVaultPlayer() {
    _channel.setMethodCallHandler((call) async {
      _open[call.arguments]?.ended.value =
          call.method == 'completed' ? VideoEnd.completed : VideoEnd.failed;
    });
  }

  static const _channel = MethodChannel('vaultberry/video');

  final Map<int, _PlatformVideo> _open = {};

  @override
  Future<OpenVideo> open(VaultItem video) async {
    final Map<Object?, Object?>? reply;
    try {
      reply = await _channel.invokeMethod('open', {
        'id': video.id,
        'size': video.size,
      });
    } on MissingPluginException {
      throw const VideoException();
    } on PlatformException {
      throw const VideoException();
    }
    if (reply
        case {
          'texture': final int texture,
          'width': final int width,
          'height': final int height,
          'duration': final int duration,
          'quarterTurns': final int quarterTurns,
        }) {
      return _open[texture] = _PlatformVideo(
        this,
        textureId: texture,
        aspectRatio: width > 0 && height > 0 ? width / height : 16 / 9,
        duration: Duration(milliseconds: duration < 0 ? 0 : duration),
        quarterTurns: quarterTurns,
      );
    }
    throw const VideoException();
  }
}

class _PlatformVideo implements OpenVideo {
  _PlatformVideo(
    this._player, {
    required this.textureId,
    required this.aspectRatio,
    required this.duration,
    required this.quarterTurns,
  });

  final PlatformVaultPlayer _player;

  @override
  final int textureId;
  @override
  final double aspectRatio;
  @override
  final Duration duration;
  @override
  final int quarterTurns;
  @override
  final ValueNotifier<VideoEnd?> ended = ValueNotifier(null);

  @override
  Future<void> play() {
    ended.value = null;
    return _call('play');
  }

  @override
  Future<void> pause() => _call('pause');

  @override
  Future<void> seek(Duration position) {
    ended.value = null;
    return _call('seek', {'position': position.inMilliseconds});
  }

  @override
  Future<Duration> position() async => Duration(
        milliseconds: await PlatformVaultPlayer._channel.invokeMethod<int>(
              'position',
              {'texture': textureId},
            ) ??
            0,
      );

  @override
  Future<void> close() {
    _player._open.remove(textureId);
    return _call('close');
  }

  Future<void> _call(String method, [Map<String, Object?> more = const {}]) =>
      PlatformVaultPlayer._channel.invokeMethod<void>(
        method,
        {'texture': textureId, ...more},
      );
}

/// The video player. Tests override it with a fake.
final vaultPlayerProvider = Provider<VaultPlayer>(
  (ref) => PlatformVaultPlayer(),
);
