import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/files/file_type.dart';

void main() {
  FileType of(String name, List<int> start) =>
      FileType.of(name, Uint8List.fromList(start));

  test('the content decides where it is clear', () {
    expect(of('scan', ascii.encode('%PDF-1.7')), FileType.pdf);
    expect(of('scan.txt', ascii.encode('\n\n%PDF-1.4')), FileType.pdf);
    expect(of('photo.pdf', [0xFF, 0xD8, 0xFF, 0xE0]), FileType.image);
    expect(of('x', ascii.encode('RIFF1234WEBPVP8 ')), FileType.image);
    expect(of('x.wav', ascii.encode('RIFF1234WAVEfmt ')), FileType.audio);
    expect(of('main.rs', utf8.encode('fn main() {} // é')), FileType.text);
    expect(of('x.bin', [1, 2, 0, 3]), FileType.other);
    expect(of('backup.zip', ascii.encode('PK\x03\x04')), FileType.other);
    expect(of('nothing', []), FileType.other);
    expect(of('nothing.txt', []), FileType.text);
  });

  test('Office files', () {
    final zip = ascii.encode('PK\x03\x04');
    const old = [0xD0, 0xCF, 0x11, 0xE0, 0xA1, 0xB1, 0x1A, 0xE1];
    expect(of('Letter.DOCX', zip), FileType.office);
    expect(of('letter.docx', old), FileType.lockedOffice);
    expect(of('letter.doc', old), FileType.oldOffice);
    expect(of('installer.msi', old), FileType.other);
  });

  test('text in several encodings', () {
    String decode(List<int> bytes, {bool isCut = false}) =>
        decodeText(Uint8List.fromList(bytes), isCut: isCut);
    expect(decode(utf8.encode('café €')), 'café €');
    expect(decode([0xEF, 0xBB, 0xBF, 0x61]), 'a');
    expect(decode([0xFF, 0xFE, 0x61, 0, 0xAC, 0x20]), 'a€');
    expect(decode([0xFE, 0xFF, 0, 0x61, 0x20, 0xAC]), 'a€');
    expect(decode([0x63, 0xE9, 0x20, 0x80]), 'cé €');
    // Cut anywhere in a character.
    final emoji = utf8.encode('ab😀');
    for (var end = 2; end < emoji.length; end++) {
      expect(decode(emoji.sublist(0, end), isCut: true), 'ab');
    }
    expect(decode(emoji, isCut: true), startsWith('ab'));
  });

  test('long lines are divided, but not an emoji', () {
    expect(splitLines('a\r\nb\n\nc'), ['a', 'b', '', 'c']);
    expect(splitLines('abc😀de', longest: 4), ['abc😀', 'de']);
  });
}
