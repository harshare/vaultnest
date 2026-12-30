import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/rust/api/vault.dart';

/// What to choose from the phone. The names must match `MediaTransfer.kt`.
enum PickKind {
  /// Photos and videos.
  media,
  files,

  /// Photos of a document.
  photos,

  /// One PDF.
  pdf,
}

/// Why moving something in or out of the vault failed.
enum TransferFailure {
  /// The vault locked meanwhile.
  locked,

  /// The user stopped it.
  cancelled,

  /// The phone couldn't read the picked item.
  unreadable,

  /// A PDF with more pages than a document can have.
  tooLong,

  /// Not available on this device.
  unsupported,

  /// Anything else, such as a full disk.
  failed,
}

/// Thrown when a transfer fails. Carries no file name or content.
class TransferException implements Exception {
  const TransferException(this.reason);

  final TransferFailure reason;

  @override
  String toString() => 'TransferException(${reason.name})';
}

/// One item that is now in the vault.
class ImportedItem {
  const ImportedItem({required this.id, required this.canDeleteOriginal});

  final String id;

  /// Whether its original is in the phone's gallery and can be deleted.
  final bool canDeleteOriginal;
}

/// A photo that is now a page of the scan.
class ScannedPhoto {
  const ScannedPhoto({required this.page, required this.canDeleteOriginal});

  /// The page's id.
  final int page;

  /// Like [ImportedItem.canDeleteOriginal].
  final bool canDeleteOriginal;
}

/// Moves items between the phone and the vault.
///
/// Their content never enters Dart: Android streams it straight to and from
/// the Rust core, and nothing is copied to a cache. Picked items are known
/// here only by their position in the pick, so not even names pass through.
///
/// All methods throw [TransferException].
abstract interface class MediaTransfer {
  /// Lets the user choose items. Returns how many; 0 if they cancelled.
  Future<int> pick(PickKind kind);

  /// Encrypts the picked item at [index] into the vault. [onProgress] gets
  /// fractions from 0 to 1, if the size is known.
  Future<ImportedItem> import(
    int index, {
    required void Function(double) onProgress,
    String? albumId,
  });

  /// Adds the picked photo at [index] to the unsaved scan.
  Future<ScannedPhoto> scan(int index);

  /// Encrypts the picked PDF into the vault as a document, with a picture of
  /// each page.
  Future<ImportedItem> importPdf({
    required void Function(double) onProgress,
  });

  /// Makes a running [import] or [importPdf] stop with
  /// [TransferFailure.cancelled].
  Future<void> cancelImport();

  /// Asks the user, on an Android screen, to delete the originals at
  /// [indexes] from the gallery. Returns whether they agreed.
  Future<bool> deleteOriginals(List<int> indexes);

  /// Forgets the picked items.
  Future<void> release();

  /// Asks where to export, on phones that need it (before Android 10).
  /// Returns whether to go on.
  Future<bool> prepareExport();

  /// Writes a decrypted copy to the gallery, or to Downloads if it isn't a
  /// photo or video.
  Future<void> export(VaultItem item);
}

/// [MediaTransfer] on `MediaTransfer.kt`.
class PlatformMediaTransfer implements MediaTransfer {
  PlatformMediaTransfer() {
    _channel.setMethodCallHandler((call) async {
      if (call.method == 'progress') {
        _onProgress?.call((call.arguments as num).toDouble());
      }
    });
  }

  static const _channel = MethodChannel('vaultberry/media');

  void Function(double)? _onProgress;

  @override
  Future<int> pick(PickKind kind) async =>
      await _invoke<int>('pick', kind.name) ?? 0;

  @override
  Future<ImportedItem> import(
    int index, {
    required void Function(double) onProgress,
    String? albumId,
  }) async {
    return await _import(
      'import',
      {'index': index, 'albumId': albumId},
      onProgress,
    );
  }

  @override
  Future<ImportedItem> importPdf({
    required void Function(double) onProgress,
  }) =>
      _import('importPdf', const {'index': 0}, onProgress);

  @override
  Future<ScannedPhoto> scan(int index) async {
    final reply = await _invoke<Map<Object?, Object?>>(
      'scan',
      {'index': index},
    );
    if (reply case {'page': final int page, 'deletable': final bool can}) {
      return ScannedPhoto(page: page, canDeleteOriginal: can);
    }
    throw const TransferException(TransferFailure.failed);
  }

  Future<ImportedItem> _import(
    String method,
    Map<String, Object?> arguments,
    void Function(double) onProgress,
  ) async {
    _onProgress = onProgress;
    try {
      final reply = await _invoke<Map<Object?, Object?>>(method, arguments);
      if (reply case {'id': final String id, 'deletable': final bool can}) {
        return ImportedItem(id: id, canDeleteOriginal: can);
      }
      throw const TransferException(TransferFailure.failed);
    } finally {
      _onProgress = null;
    }
  }

  @override
  Future<void> cancelImport() => _invoke<void>('cancelImport');

  @override
  Future<bool> deleteOriginals(List<int> indexes) async =>
      await _invoke<bool>('deleteOriginals', indexes) ?? false;

  @override
  Future<void> release() => _invoke<void>('release');

  @override
  Future<bool> prepareExport() async =>
      await _invoke<bool>('prepareExport') ?? false;

  @override
  Future<void> export(VaultItem item) => _invoke<void>('export', {
        'id': item.id,
        // Only the PDF of a document is exported, whatever it is called.
        'name': item.kind == ItemKind.document &&
                !item.name.toLowerCase().endsWith('.pdf')
            ? '${item.name}.pdf'
            : item.name,
        'createdAt': item.createdAt,
        // Must match MediaTransfer.kt.
        'kind': switch (item.kind) {
          ItemKind.photo => 0,
          ItemKind.video => 1,
          ItemKind.document || ItemKind.file => 2,
        },
      });

  static Future<T?> _invoke<T>(String method, [Object? arguments]) async {
    try {
      return await _channel.invokeMethod<T>(method, arguments);
    } on MissingPluginException {
      throw const TransferException(TransferFailure.unsupported);
    } on PlatformException catch (e) {
      throw TransferException(
        TransferFailure.values.asNameMap()[e.code] ?? TransferFailure.failed,
      );
    }
  }
}

/// Moves media in and out. Tests override it with a fake.
final mediaTransferProvider = Provider<MediaTransfer>(
  (ref) => PlatformMediaTransfer(),
);
