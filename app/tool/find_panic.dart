import 'dart:convert';
import 'dart:io';

/// Finds the source file that a crash report's "Rust" line is about:
///
///     dart run tool/find_panic.dart e40c292c:218
///
/// Run it in `app/`, at the commit that was released. The report has a hash
/// of the path instead of the path; `rust/src/panics.rs` says why.
void main(List<String> arguments) {
  final [hash, ...line] = arguments.single.split(':');
  final home = Platform.environment['HOME'];
  final found = findPanic(hash, [
    for (final root in [
      '../core/src',
      '../scan/src',
      'rust/src',
      if (home != null) '$home/.cargo/registry/src',
    ])
      if (Directory(root).existsSync()) Directory(root).absolute,
  ]);
  for (final path in found) {
    stdout.writeln([path, ...line].join(':'));
  }
  if (found.isEmpty) {
    stderr.writeln('No source file here has that hash.');
    exitCode = 1;
  }
}

/// The Rust files under [roots] whose [panicHash] is [hash].
List<String> findPanic(String hash, List<Directory> roots) => [
      for (final root in roots)
        for (final file in root.listSync(recursive: true))
          if (file is File &&
              file.path.endsWith('.rs') &&
              panicHash(file.uri.normalizePath().path) == hash)
            file.path,
    ];

/// The same as `pack` in `rust/src/panics.rs`.
String panicHash(String path) {
  final src = path.lastIndexOf('/src/');
  final start = src <= 0 ? -1 : path.lastIndexOf('/', src - 1);
  var hash = 0x811c9dc5;
  for (final byte in utf8.encode(path.substring(start + 1))) {
    hash = ((hash ^ byte) * 0x01000193) & 0xffffffff;
  }
  return hash.toRadixString(16).padLeft(8, '0');
}
