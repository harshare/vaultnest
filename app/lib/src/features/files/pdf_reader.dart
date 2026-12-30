import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

/// Draws PDFs from the vault without writing a decrypted file.
// An interface with one method, so tests can swap in a fake.
abstract interface class PdfReader {
  /// Opens the PDF with this item [id]. Throws [PdfException].
  Future<OpenPdf> open(String id);
}

/// Why a PDF can't be shown.
enum PdfFailure {
  /// It is protected by a password.
  password,

  /// This phone's version of Android can't do it.
  unsupported,

  /// It is damaged, or no PDF.
  unreadable,
}

/// Thrown when a PDF or a page can't be shown. Says nothing about the PDF.
class PdfException implements Exception {
  const PdfException(this.reason);

  final PdfFailure reason;
}

/// An open PDF. Call [close] when done with it.
abstract class OpenPdf {
  int get pageCount;

  /// A picture (JPEG) of a page, counted from 0. Its longest side has [side]
  /// pixels. Throws [PdfException].
  Future<Uint8List> page(int page, {required int side});

  Future<void> close();
}

/// [PdfReader] on `VaultPdf.kt`: Android's own PDF renderer, in a process
/// that can't reach the vault. The Rust core decrypts the ranges it asks for
/// in memory. On iOS, `VaultPdf.swift` draws them in the app itself.
class PlatformPdfReader implements PdfReader {
  const PlatformPdfReader();

  @override
  Future<OpenPdf> open(String id) async {
    final reply = await _call<Map<Object?, Object?>>('open', {'id': id});
    if (reply case {'document': final int document, 'pages': final int pages}) {
      return _PlatformPdf(document, pages);
    }
    throw const PdfException(PdfFailure.unreadable);
  }
}

class _PlatformPdf implements OpenPdf {
  const _PlatformPdf(this._document, this.pageCount);

  final int _document;

  @override
  final int pageCount;

  @override
  Future<Uint8List> page(int page, {required int side}) async {
    final picture = await _call<Uint8List>('page', {
      'document': _document,
      'page': page,
      'side': side,
    });
    // A copy, because messages can't be changed and the caller zeroes it.
    return Uint8List.fromList(
      picture ?? (throw const PdfException(PdfFailure.unreadable)),
    );
  }

  @override
  Future<void> close() => _call<void>('close', {'document': _document});
}

const _channel = MethodChannel('vaultberry/pdf');

Future<T?> _call<T>(String method, Map<String, Object?> arguments) async {
  try {
    return await _channel.invokeMethod<T>(method, arguments);
  } on MissingPluginException {
    throw const PdfException(PdfFailure.unsupported);
  } on PlatformException catch (e) {
    throw PdfException(
      PdfFailure.values.asNameMap()[e.code] ?? PdfFailure.unreadable,
    );
  }
}

/// The PDF reader. Tests override it with a fake.
final pdfReaderProvider = Provider<PdfReader>(
  (ref) => const PlatformPdfReader(),
);
