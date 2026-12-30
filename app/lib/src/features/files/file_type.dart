import 'dart:convert';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';

/// How the app shows an imported file.
enum FileType {
  pdf(Icons.picture_as_pdf_outlined),
  image(Icons.image_outlined),
  video(Icons.movie_outlined),
  audio(Icons.audio_file_outlined),
  text(Icons.description_outlined),

  /// Word, PowerPoint and Excel: what they say, without the layout.
  office(Icons.article_outlined),

  /// The same, but encrypted with a password.
  lockedOffice(Icons.article_outlined),

  /// Word, PowerPoint and Excel files in the format from before 2007.
  oldOffice(Icons.article_outlined),

  /// Can't be shown.
  other(Icons.insert_drive_file_outlined);

  const FileType(this.icon);

  final IconData icon;

  /// What the name alone says, for lists. [other] if it says nothing.
  static FileType ofName(String name) {
    final dot = name.lastIndexOf('.');
    if (dot < 0) return other;
    final extension = name.substring(dot + 1).toLowerCase();
    return _extensions.entries
            .where((entry) => entry.value.contains(extension))
            .firstOrNull
            ?.key ??
        other;
  }

  /// What a file is, by its [name] and how its content starts. Names can be
  /// wrong or missing, so the content decides where it is clear.
  static FileType of(String name, Uint8List start) {
    bool has(List<int> bytes, [int at = 0]) =>
        start.length >= at + bytes.length &&
        bytes.indexed.every((byte) => start[at + byte.$1] == byte.$2);
    final named = ofName(name);
    if (_isPdf(start)) return pdf;
    if (has(const [0xFF, 0xD8, 0xFF]) ||
        has(const [0x89, 0x50, 0x4E, 0x47]) ||
        has(ascii.encode('GIF8')) ||
        has(ascii.encode('RIFF')) && has(ascii.encode('WEBP'), 8)) {
      return image;
    }
    // The format of old Office files, which is also around encrypted new ones.
    if (has(const [0xD0, 0xCF, 0x11, 0xE0])) {
      return switch (named) {
        office => lockedOffice,
        oldOffice => oldOffice,
        _ => other,
      };
    }
    if (named != other) return named;
    return start.isNotEmpty && looksLikeText(start) ? text : other;
  }

  static const Map<FileType, Set<String>> _extensions = {
    pdf: {'pdf'},
    image: {
      'jpg', 'jpeg', 'jfif', 'png', 'gif', 'webp', 'bmp', //
      'heic', 'heif', 'avif',
    },
    video: {'mp4', 'm4v', 'mov', '3gp', 'mkv', 'webm'},
    audio: {
      'mp3', 'm4a', 'aac', 'wav', 'ogg', 'oga', 'opus', 'flac', 'amr', //
      'mid', 'midi',
    },
    text: {
      'txt', 'text', 'md', 'csv', 'tsv', 'json', 'xml', 'yaml', 'yml', //
      'html', 'htm', 'log', 'ini', 'srt', 'vcf', 'ics', 'eml', 'svg',
    },
    office: {
      'docx', 'docm', 'dotx', 'dotm', 'pptx', 'pptm', 'ppsx', 'ppsm', //
      'potx', 'xlsx', 'xlsm', 'xltx', 'xltm',
    },
    oldOffice: {'doc', 'dot', 'ppt', 'pps', 'xls', 'xlt'},
  };

  /// Some PDFs have a few other bytes first, which readers accept.
  static bool _isPdf(Uint8List start) => latin1
      .decode(Uint8List.sublistView(start, 0, start.length.clamp(0, 1024)))
      .contains('%PDF-');
}

/// Whether [start] has none of the bytes that text never has.
bool looksLikeText(Uint8List start) {
  if (_byteOrder(start) != null) return true;
  return start.every(
    (byte) =>
        byte >= 0x20 && byte != 0x7F ||
        const {9, 10, 12, 13, 27}.contains(byte),
  );
}

Endian? _byteOrder(Uint8List bytes) => switch (bytes) {
      [0xFF, 0xFE, ...] => Endian.little,
      [0xFE, 0xFF, ...] => Endian.big,
      _ => null,
    };

/// Decodes a text file: UTF-8, UTF-16 if it says so, or else the encoding of
/// older Windows programs. [isCut] if there is more, so the last character
/// can be incomplete.
String decodeText(Uint8List bytes, {bool isCut = false}) {
  if (_byteOrder(bytes) case final order?) {
    final data = ByteData.sublistView(bytes);
    return String.fromCharCodes([
      for (var i = 2; i + 1 < bytes.length; i += 2) data.getUint16(i, order),
    ]);
  }
  var end = bytes.length;
  if (isCut) {
    // Back to the start of the last character.
    while (end > 0 && bytes.length - end < 3 && bytes[end - 1] & 0xC0 == 0x80) {
      end--;
    }
    if (end > 0 && bytes[end - 1] >= 0xC0) end--;
  }
  try {
    return utf8.decode(Uint8List.sublistView(bytes, 0, end));
  } on FormatException {
    return String.fromCharCodes([
      for (final byte in bytes)
        if (byte >= 0x80 && byte < 0xA0) _windows1252[byte - 0x80] else byte,
    ]);
  }
}

/// Where Windows-1252 differs from Latin-1.
const _windows1252 = [
  0x20AC, 0x81, 0x201A, 0x192, 0x201E, 0x2026, 0x2020, 0x2021, //
  0x2C6, 0x2030, 0x160, 0x2039, 0x152, 0x8D, 0x17D, 0x8F,
  0x90, 0x2018, 0x2019, 0x201C, 0x201D, 0x2022, 0x2013, 0x2014,
  0x2DC, 0x2122, 0x161, 0x203A, 0x153, 0x9D, 0x17E, 0x178,
];

/// The lines of a text, for a list that builds only those on screen. Very
/// long ones, as in files made by programs, are divided.
List<String> splitLines(String text, {int longest = 2000}) => [
      for (final line in const LineSplitter().convert(text))
        if (line.length <= longest) line else ..._divide(line, longest),
    ];

Iterable<String> _divide(String line, int longest) sync* {
  var start = 0;
  while (start < line.length) {
    var end = (start + longest).clamp(0, line.length);
    // Not between the two halves of an emoji.
    if (end < line.length && line.codeUnitAt(end) & 0xFC00 == 0xDC00) end++;
    yield line.substring(start, end);
    start = end;
  }
}
