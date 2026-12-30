import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/features/files/pdf_reader.dart';
import 'package:vault/src/features/media/vault_player.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/load_rust.dart';
import 'package:vault/src/vault/vault_repository.dart';

import 'plaintext_files.dart';

/// Draws PDFs through the real Kotlin or Swift and Rust code: on Android in the
/// process that `PdfService.kt` runs in, which needs Android 8 or newer.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRust);

  testWidgets(
    'draws the pages of a PDF from the vault, until it locks',
    (_) async {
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
    skip: !Platform.isAndroid && !Platform.isIOS,
  );

  // iOS plays a file only if it is told what it is.
  testWidgets(
    'plays sound files from the vault on iOS',
    (_) async {
      final root = await Directory.systemTemp.createTemp('vault_sounds');
      addTearDown(() => root.delete(recursive: true));
      final repository = await BridgeVaultRepository.open(root: root);
      Uint8List secret() => Uint8List.fromList('sound test'.codeUnits);
      await repository.createVault(secret());
      await repository.unlock(secret());

      final player = PlatformVaultPlayer();
      for (final (name, content) in [
        ('wav', _wav()),
        ('mp3', _mp3()),
        ('aac', base64.decode(_aac)),
      ]) {
        final item = await repository.importBytes(
          content,
          ImportOptions(
            name: 'test.$name',
            kind: ItemKind.file,
            createdAt: 1700000000,
          ),
        );
        final sound = await player.open(item);
        expect(
          sound.duration.inMilliseconds,
          // AAC and MP3 are made of whole blocks.
          closeTo(500, 300),
          reason: name,
        );
        await sound.play();
        for (var i = 0; i < 50 && sound.ended.value == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 100));
        }
        expect(sound.ended.value, VideoEnd.completed, reason: name);
        await sound.close();
      }
      await repository.lock();
    },
    skip: !Platform.isIOS,
  );
}

/// Half a second of silence.
Uint8List _wav() {
  const rate = 8000;
  final data = ByteData(44 + rate);
  void text(int at, String text) {
    for (final (i, char) in text.codeUnits.indexed) {
      data.setUint8(at + i, char);
    }
  }

  text(0, 'RIFF');
  text(8, 'WAVEfmt ');
  text(36, 'data');
  data
    ..setUint32(4, 36 + rate, Endian.little)
    ..setUint32(16, 16, Endian.little)
    ..setUint16(20, 1, Endian.little)
    ..setUint16(22, 1, Endian.little)
    ..setUint32(24, rate, Endian.little)
    ..setUint32(28, rate * 2, Endian.little)
    ..setUint16(32, 2, Endian.little)
    ..setUint16(34, 16, Endian.little)
    ..setUint32(40, rate, Endian.little);
  return data.buffer.asUint8List();
}

/// The same: 19 frames of 417 bytes, 128 kbit/s at 44.1 kHz.
Uint8List _mp3() {
  final frame = Uint8List(417)..setAll(0, const [0xFF, 0xFB, 0x90, 0x64]);
  return Uint8List.fromList([for (var i = 0; i < 19; i++) ...frame]);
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

/// Half a second of a tone.
const _aac =
    '//lsYAFgAADQQAf/+WxgGiAAARifzD83+WdlCXQFUzvzXteruH57/PifXXHWr4ux/m/8f42AgJ'
    'GERafH8khPt/udbfK9VZdsr6b4d1zxLrXrLinYXZvKXKPK3jvV2+d9UKD3L/13v3pvvnDq/gHA'
    '+UOd+dOd+IcT4hxPZGy9ubf1prfWmt9aaP0Zo/Rmj9GaPw8BjHdJoXK/kMy3HyabULrCXRf9Ij'
    '1Ow3YuT0XJ6KL9xPPRRfsnnuMXKJ56KKKJ575fLLyiieee4xcYoogh5557jxiAxIBDzz3O9//5'
    'bGANwAABGtQYpksIUEgBMYBELi/ee/fjw//8QpVrRXrEA888DMzMwPXhh24C2PmZmQCevDCR26'
    '6UdFGbpX/lMTVOxvD1UWb7RA5Mj3/zYY1k1iPRPxFSUFAXpMXBKMPXM8woACAjUd5gseDg//ls'
    'YAdAAAD8FAAoIDWEKiEBiU//qf/+6ABISEhISEgbOyKHQMAV5ZJBcACIZEYTFgiAAAVAAAGzgP'
    '/5bGAQgAABFlQQNDQtiCZqfe+/nxz6+dV//5CMRaLO/8AgkEHrEWTETkY4Hzvj/o/V+Nx4TCQx'
    'GIxBgf/zw9uAAAFOHh7wfMHZny0GVnG2fF2tOfHHCpiJJxLcF/mmveRAIoGZWQBIFStrxcU+LV'
    'XtdC8+GGXnRoAIAGkAKgLiFACrD//5bGArAAABAp+OnZiNSIG/zcjwPy+ff7a/nzxcvV19vXfz'
    '1+5e9XbPnt1/El3JIgxWujyGc78uhTbRLUnMKbrk30DitdnS8rG46OvOM0cEKtFex2N/Boq3Hm'
    'WMrRVsaLjzG2LGykytGqaTLOdd2uu+aSaSFha6a6ZpJpIWFrpraaSaSZ4WFga6a6a6ZpJpJnZ4'
    'WFhYWumul2I/pRQs3TGtZ+aeeecgcPaODg9ywQHoEnweEi4ODlchHo4BGJni2fBIEdYiiYFVOg'
    'gN1mLJgXY6roDQALfB7XlQ1SFyGWsyZ0VZicnpsdGVEWIcmB2BtIAbgDM7su9edF3YvJ67vVkx'
    'V2Kyeq705MTdicrps9N0DqQd1jqcd0DqQd1jqcd0DqQcCpoebYp3lbqqwLjSYqRSJKRSJKRSJK'
    'RSJKRSJKRSJKRSJKRSJKRSJKRSJKRSJKRSJKRSJKXA';
