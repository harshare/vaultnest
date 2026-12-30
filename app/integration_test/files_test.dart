import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/features/files/pdf_reader.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/rust/frb_generated.dart';
import 'package:vault/src/vault/vault_repository.dart';

import 'plaintext_files.dart';

/// Draws PDFs through the real Kotlin, JNI and Rust code, in the process
/// that `PdfService.kt` runs in. Needs Android 8 or newer.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'draws the pages of a PDF from the vault, until it locks',
    (_) async {
      await RustLib.init();
      final root = await Directory.systemTemp.createTemp('vault_files');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('files test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      Future<String> add(Uint8List content) async {
        final item = await repository.importBytes(
          content,
          const ImportOptions(
            name: 'test.pdf',
            kind: ItemKind.file,
            createdAt: 1700000000,
          ),
        );
        return item.id;
      }

      const reader = PlatformPdfReader();
      const colors = [(1, 0, 0), (0, 1, 0), (0, 0, 1)];
      // Larger than what is decrypted or read at once.
      final id = await add(_pdf(colors, padding: 300000));
      final pdf = await reader.open(id);
      expect(pdf.pageCount, colors.length);
      for (final (page, (r, g, b)) in colors.indexed) {
        final (size, pixel) = await _decode(await pdf.page(page, side: 1000));
        expect(size, const ui.Size(500, 1000));
        // JPEG isn't exact.
        for (final (i, part) in [r, g, b].indexed) {
          expect(pixel[i], closeTo(part * 255, 4));
        }
      }
      await expectLater(pdf.page(99, side: 1000), _throws());

      // Two at once, and the first still works after the second is closed.
      final second = await reader.open(await add(_pdf(const [(0, 0, 0)])));
      expect(second.pageCount, 1);
      await second.close();
      await expectLater(second.page(0, side: 100), _throws());
      expect(await pdf.page(0, side: 100), isNotEmpty);

      await expectLater(reader.open(await add(utf8.encode('no'))), _throws());
      await expectLater(
        reader.open(await add(base64.decode(_withPassword))),
        _throws(PdfFailure.password),
      );

      expect(plaintextFiles(root.parent), isEmpty);
      await repository.lock();
      await expectLater(reader.open(id), _throws());
      await pdf.close();
      await pdf.close(); // twice is fine
    },
    skip: !Platform.isAndroid,
  );
}

Matcher _throws([PdfFailure reason = PdfFailure.unreadable]) => throwsA(
      isA<PdfException>().having((e) => e.reason, 'reason', reason),
    );

/// Its size, and the red, green and blue in the middle.
Future<(ui.Size, List<int>)> _decode(Uint8List jpeg) async {
  final codec = await ui.instantiateImageCodec(jpeg);
  final image = (await codec.getNextFrame()).image;
  final pixels = (await image.toByteData())!;
  final middle = (image.height ~/ 2 * image.width + image.width ~/ 2) * 4;
  return (
    ui.Size(image.width.toDouble(), image.height.toDouble()),
    [for (var i = 0; i < 3; i++) pixels.getUint8(middle + i)],
  );
}

/// A PDF with a page of each color, twice as high as wide.
Uint8List _pdf(List<(int, int, int)> colors, {int padding = 0}) {
  final kids = [for (var i = 0; i < colors.length; i++) '${3 + 2 * i} 0 R'];
  String content(int r, int g, int b) {
    final draw = '${' ' * padding}$r $g $b rg 0 0 100 200 re f';
    return '<</Length ${draw.length}>>stream\n$draw\nendstream';
  }

  String page(int number) => '<</Type/Page/Parent 2 0 R/MediaBox[0 0 100 200] '
      '/Contents ${4 + 2 * number} 0 R>>';
  final objects = [
    '<</Type/Catalog/Pages 2 0 R>>',
    '<</Type/Pages/Count ${colors.length}/Kids[${kids.join(' ')}]>>',
    for (final (i, (r, g, b)) in colors.indexed) ...[
      page(i),
      content(r, g, b),
    ],
  ];
  final file = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (final (i, object) in objects.indexed) {
    offsets.add(file.length);
    file.write('${i + 1} 0 obj\n$object\nendobj\n');
  }
  final table = file.length;
  file.write('xref\n0 ${objects.length + 1}\n0000000000 65535 f \n');
  for (final offset in offsets) {
    file.write('${'$offset'.padLeft(10, '0')} 00000 n \n');
  }
  file.write(
    'trailer<</Size ${objects.length + 1}/Root 1 0 R>>\n'
    'startxref\n$table\n%%EOF\n',
  );
  return ascii.encode(file.toString());
}

/// An empty page, protected with a password.
const _withPassword =
    'JVBERi0xLjMKJeLjz9MKMSAwIG9iago8PAovUHJvZHVjZXIgPGQ1ZTQwNjA0MmQ+Cj4+CmVu'
    'ZG9iagoyIDAgb2JqCjw8Ci9UeXBlIC9QYWdlcwovQ291bnQgMQovS2lkcyBbIDQgMCBSIF0K'
    'Pj4KZW5kb2JqCjMgMCBvYmoKPDwKL1R5cGUgL0NhdGFsb2cKL1BhZ2VzIDIgMCBSCj4+CmVu'
    'ZG9iago0IDAgb2JqCjw8Ci9UeXBlIC9QYWdlCi9SZXNvdXJjZXMgPDwKPj4KL01lZGlhQm94'
    'IFsgMC4wIDAuMCA1MCA1MCBdCi9QYXJlbnQgMiAwIFIKPj4KZW5kb2JqCjUgMCBvYmoKPDwK'
    'L1YgMgovUiAzCi9MZW5ndGggMTI4Ci9QIDQyOTQ5NjcyOTIKL0ZpbHRlciAvU3RhbmRhcmQK'
    'L08gPDUzZWUzYWY2MTEyZjUyYWYxNmUxMTE5YWRlMGQ4MzI4ODJkNjhkYmNmNGNiNDMyNTM4'
    'MTQ1YzU3YTQxM2QwYzA+Ci9VIDxlZDBkYWUwOTU0ZjYwODVkNWNlYWNiZmUyNDg2MjRlNjI4'
    'YmY0ZTVlNGU3NThhNDE2NDAwNGU1NmZmZmEwMTA4Pgo+PgplbmRvYmoKeHJlZgowIDYKMDAw'
    'MDAwMDAwMCA2NTUzNSBmIAowMDAwMDAwMDE1IDAwMDAwIG4gCjAwMDAwMDAwNTkgMDAwMDAg'
    'biAKMDAwMDAwMDExOCAwMDAwMCBuIAowMDAwMDAwMTY3IDAwMDAwIG4gCjAwMDAwMDAyNTkg'
    'MDAwMDAgbiAKdHJhaWxlcgo8PAovU2l6ZSA2Ci9Sb290IDMgMCBSCi9JbmZvIDEgMCBSCi9J'
    'RCBbIDwzNzMzMzIzMTYyMzU2NDM0MzUzNDY2NjI2MzM5NjYzMjMyMzE2NjM1Mzg2MzMwMzcz'
    'MTM5Mzc2NjMwNjYzMTMyPiA8MzczMzMyMzE2MjM1NjQzNDM1MzQ2NjYyNjMzOTY2MzIzMjMx'
    'NjYzNTM4NjMzMDM3MzEzOTM3NjYzMDY2MzEzMj4gXQovRW5jcnlwdCA1IDAgUgo+PgpzdGFy'
    'dHhyZWYKNDc0CiUlRU9GCg==';
