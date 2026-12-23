import 'dart:io';

/// Files under [dir] that start like a JPEG, a PDF or an MP4, or are the file
/// that CameraX's recorder is told about but must never get.
List<String> plaintextFiles(Directory dir) {
  final found = <String>[];
  for (final file in dir.listSync(recursive: true, followLinks: false)) {
    if (file is! File) continue;
    if (file.path.endsWith('/unused')) found.add('recorder output');
    final RandomAccessFile open;
    try {
      open = file.openSync();
    } on FileSystemException {
      continue; // gone again
    }
    final start = open.readSync(12);
    open.closeSync();
    final jpeg = start.length > 2 &&
        start[0] == 0xFF &&
        start[1] == 0xD8 &&
        start[2] == 0xFF;
    final mp4 =
        start.length > 8 && String.fromCharCodes(start.sublist(4, 8)) == 'ftyp';
    final pdf = start.length > 5 &&
        String.fromCharCodes(start.sublist(0, 5)) == '%PDF-';
    if (jpeg) found.add('JPEG');
    if (pdf) found.add('PDF');
    if (mp4) found.add('MP4');
  }
  return found;
}
