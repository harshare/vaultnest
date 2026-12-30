import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:vault/src/features/files/pdf_reader.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Longest side a photo is decoded at. Enough to zoom in, and it keeps a
/// 200-megapixel photo from taking 800 MB of memory.
const _maxPhotoSide = 4096;

/// Longest side of a scanned page while it is checked before saving.
const _previewSide = 1200;

/// A photo, thumbnail or document page from the vault, decrypted into memory
/// when it is about to be shown.
///
/// Decoded images are kept only in Flutter's image cache, which has a size
/// limit and is emptied on lock and after deleting. The `Image` widget also
/// holds back loading while a list is scrolled fast, so flinging through
/// thousands of thumbnails doesn't decrypt the ones that fly past.
@immutable
class VaultImage extends ImageProvider<VaultImage> {
  const VaultImage._(this._key, this._read);

  VaultImage.thumbnail(VaultRepository repository, String id)
      : this._(('thumbnail', id), () => repository.readThumbnail(id));

  /// The photo that a page of the unsaved scan is cut from.
  VaultImage.scanPhoto(VaultRepository repository, int page)
      : this._(('scan photo', page), () => repository.scanPhoto(page));

  /// A page of the unsaved scan as it will be saved, but smaller.
  VaultImage.scanPreview(VaultRepository repository, ScannedPage page)
      : this._(
          ('scan', page.id, page.corners.join(' '), page.quarterTurns),
          () => repository.scanPreview(page.id, maxSide: _previewSide),
        );

  /// A page of a copy that is about to be shared, as it will be shared.
  VaultImage.safePage(VaultRepository repository, int copy, int page)
      : this._(
          ('safe page', copy, page),
          () => repository.safePage(copy, page),
        );

  /// A page of an imported PDF, counted from 0. Its longest side has [side]
  /// pixels.
  VaultImage.pdfPage(OpenPdf pdf, int page, {required int side})
      : this._(('pdf page', pdf, page), () => pdf.page(page, side: side));

  /// The whole photo, scaled down if it is very large.
  static ImageProvider<Object> photo(VaultRepository repository, String id) =>
      ResizeImage(
        VaultImage._(('photo', id), () => repository.readBytes(id)),
        width: _maxPhotoSide,
        height: _maxPhotoSide,
        policy: ResizeImagePolicy.fit,
      );

  /// A page of a document, counted from 0. Scaled down to [side] if given.
  static ImageProvider<Object> page(
    VaultRepository repository,
    String id,
    int page, {
    int side = _maxPhotoSide,
  }) =>
      ResizeImage(
        VaultImage._(('page', id, page), () => repository.readPage(id, page)),
        width: side,
        height: side,
        policy: ResizeImagePolicy.fit,
      );

  /// What it shows. Equal keys share a decoded image.
  final Object _key;
  final Future<Uint8List?> Function() _read;

  @override
  Future<VaultImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(VaultImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(codec: _load(decode), scale: 1);

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final bytes = await _read();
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
  bool operator ==(Object other) => other is VaultImage && other._key == _key;

  @override
  int get hashCode => _key.hashCode;

  @override
  String toString() => 'VaultImage';
}
