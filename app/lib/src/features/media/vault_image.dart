import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Longest side a photo is decoded at. Enough to zoom in, and it keeps a
/// 200-megapixel photo from taking 800 MB of memory.
const _maxPhotoSide = 4096;

/// A photo or thumbnail from the vault, decrypted into memory when it is
/// about to be shown.
///
/// Decoded images are kept only in Flutter's image cache, which has a size
/// limit and is emptied on lock and after deleting. The `Image` widget also
/// holds back loading while a list is scrolled fast, so flinging through
/// thousands of thumbnails doesn't decrypt the ones that fly past.
@immutable
class VaultImage extends ImageProvider<VaultImage> {
  const VaultImage.thumbnail(this.repository, this.id) : _thumbnail = true;

  const VaultImage._full(this.repository, this.id) : _thumbnail = false;

  /// The whole photo, scaled down if it is very large.
  static ImageProvider<Object> photo(VaultRepository repository, String id) =>
      ResizeImage(
        VaultImage._full(repository, id),
        width: _maxPhotoSide,
        height: _maxPhotoSide,
        policy: ResizeImagePolicy.fit,
      );

  final VaultRepository repository;
  final String id;
  final bool _thumbnail;

  @override
  Future<VaultImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(VaultImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final bytes = _thumbnail
          ? await repository.readThumbnail(id)
          : await repository.readBytes(id);
      if (bytes == null) throw const VaultException(VaultError.notFound);
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      bytes.fillRange(0, bytes.length, 0);
      return await decode(buffer);
    } on Object {
      // Or a failure would be cached and never tried again.
      scheduleMicrotask(
        () => PaintingBinding.instance.imageCache.evict(this),
      );
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is VaultImage && other.id == id && other._thumbnail == _thumbnail;

  @override
  int get hashCode => Object.hash(id, _thumbnail);

  @override
  String toString() => 'VaultImage';
}
