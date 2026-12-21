import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// A photo the user picked, held in memory only.
class PickedPhoto {
  const PickedPhoto({required this.name, required this.bytes});

  /// The file's display name. Never log it.
  final String name;

  /// The photo's bytes. Zero-fill after import.
  final Uint8List bytes;
}

/// Thrown when picking fails. Carries no file name or content.
class PhotoPickException implements Exception {
  const PhotoPickException(this.reason);

  /// What went wrong.
  final PhotoPickFailure reason;
}

/// Why picking failed.
enum PhotoPickFailure {
  /// Larger than [PlatformPhotoPicker.maxBytes].
  tooLarge,

  /// Not available on this platform yet.
  unsupported,

  /// The picked file could not be read.
  unreadable,
}

/// Lets the user choose one photo from the system picker.
// An interface with one method, so tests can swap in a fake.
abstract interface class PhotoPicker {
  /// The chosen photo, or `null` if the user cancelled. Throws
  /// [PhotoPickException].
  Future<PickedPhoto?> pickPhoto();
}

/// Uses the Android system photo picker through `MainActivity`. The photo
/// is read from its content URI straight into memory: no copy is written to
/// a cache or temp file, unlike common picker plugins.
class PlatformPhotoPicker implements PhotoPicker {
  const PlatformPhotoPicker();

  /// Must match `MAX_PHOTO_BYTES` in `MainActivity.kt`.
  static const int maxBytes = 64 * 1024 * 1024;

  static const MethodChannel _channel = MethodChannel('vaultnest/photo_picker');

  @override
  Future<PickedPhoto?> pickPhoto() async {
    final Map<Object?, Object?>? result;
    try {
      result = await _channel.invokeMapMethod<Object?, Object?>('pickPhoto');
    } on MissingPluginException {
      throw const PhotoPickException(PhotoPickFailure.unsupported);
    } on PlatformException catch (e) {
      throw PhotoPickException(
        e.code == 'too_large'
            ? PhotoPickFailure.tooLarge
            : PhotoPickFailure.unreadable,
      );
    }
    if (result == null) return null;
    final name = result['name'];
    final bytes = result['bytes'];
    if (name is! String || bytes is! Uint8List) {
      throw const PhotoPickException(PhotoPickFailure.unreadable);
    }
    // Channel replies arrive as unmodifiable views on Android, which the
    // repository could not zero after import. Hand over a writable copy;
    // the read-only original can only be freed, not wiped.
    return PickedPhoto(name: name, bytes: Uint8List.fromList(bytes));
  }
}

/// The photo picker. Tests override it with a fake.
final photoPickerProvider = Provider<PhotoPicker>(
  (ref) => const PlatformPhotoPicker(),
);
