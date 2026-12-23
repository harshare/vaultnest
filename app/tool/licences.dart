import 'dart:convert';
import 'dart:io';

/// Collects the licences of the Rust crates, the Android libraries and the
/// text models, for the "Licences" page. Flutter finds those of the Dart
/// packages by itself.
///
///     dart run tool/licences.dart           writes licences/libraries.txt
///     dart run tool/licences.dart --check   fails if that file is out of date
///
/// Run it in `app/`, after changing a dependency. `release.sh` checks it.
Future<void> main(List<String> arguments) async {
  final file = File('licences/libraries.txt');
  final licences = Licences();
  final model = _read('../scan/models/LICENSE');
  final apache = model.substring(model.indexOf('Apache License')).trimLeft();
  licences
    ..add('PaddleOCR text recognition models', _modelNotice + model)
    ..add('Rust standard library', _rustNotice + apache);
  await _addCrates(licences, apache);
  await _addAndroidLibraries(licences, apache);
  final text = licences.toString();
  if (!arguments.contains('--check')) {
    file.writeAsStringSync(text);
  } else if (file.readAsStringSync() != text) {
    stderr.writeln(
      'licences/libraries.txt is out of date: run "dart run '
      'tool/licences.dart" in app/ and commit it.',
    );
    exitCode = 1;
  }
}

// The Apache licence asks for a note of what was changed.
const _modelNotice = '''
PP-OCRv6 "small" models by the PaddleOCR project, as published by RapidOCR.
Changed for this app: the recognition model knows fewer characters.

''';

const _rustNotice = '''
Copyright (c) The Rust Project Contributors

''';

/// Licence texts, and what each one is for, in the format that Flutter reads.
class Licences {
  final _names = <String, Set<String>>{};

  void add(String name, String text) {
    final tidy = const LineSplitter()
        .convert(text)
        .map((line) => line.trimRight())
        .join('\n')
        .trim();
    // An empty text, or one with the separator in it, would garble the page.
    if (tidy.isEmpty || '\n$tidy\n'.contains(_separator)) {
      throw FormatException('No usable licence text', name);
    }
    _names.putIfAbsent(tidy, () => {}).add(name);
  }

  static final _separator = '\n${'-' * 80}\n';

  @override
  String toString() {
    final entries = [
      for (final MapEntry(key: text, value: names) in _names.entries)
        '${(names.toList()..sort()).join('\n')}\n\n$text',
    ]..sort();
    return '${entries.join(_separator)}\n';
  }
}

/// Whether a crate's licence file [name] is needed. Where the crate offers a
/// choice, this app uses it under the MIT licence.
bool isNeededLicence(String name, String? expression) {
  final upper = name.toUpperCase();
  if (!RegExp('LICEN[CS]E|COPYING|COPYRIGHT|NOTICE').hasMatch(upper)) {
    return false;
  }
  final choice = expression != null &&
      expression.contains(RegExp(r'\bMIT\b')) &&
      expression.contains(RegExp(' OR |/')) &&
      !expression.contains(' AND ');
  return !choice || upper.contains('MIT') || upper.contains('NOTICE');
}

/// The crates that are compiled into the app, on any kind of phone.
Future<void> _addCrates(Licences licences, String apache) async {
  final metadata = jsonDecode(
    await _run('cargo', [
      'metadata',
      '--format-version=1',
      '--locked',
      '--manifest-path=rust/Cargo.toml',
      for (final target in [
        'aarch64-linux-android',
        'armv7-linux-androideabi',
        'x86_64-linux-android',
      ])
        '--filter-platform=$target',
    ]),
  ) as Map<String, dynamic>;
  List<Map<String, dynamic>> list(Object? value) =>
      (value! as List).cast<Map<String, dynamic>>();
  final resolve = metadata['resolve'] as Map<String, dynamic>;
  final packages = {
    for (final package in list(metadata['packages'])) package['id']: package,
  };
  final nodes = {
    for (final node in list(resolve['nodes'])) node['id']: node,
  };
  bool runsInCompiler(Map<String, dynamic> package) => list(package['targets'])
      .any((target) => (target['kind'] as List).contains('proc-macro'));

  final seen = <Object?>{};
  final open = <Object?>[resolve['root']];
  while (open.isNotEmpty) {
    final id = open.removeLast();
    final package = packages[id]!;
    if (runsInCompiler(package) || !seen.add(id)) continue;
    for (final dependency in list(nodes[id]!['deps'])) {
      // Neither build scripts nor tests: those have a kind.
      if (list(dependency['dep_kinds']).any((kind) => kind['kind'] == null)) {
        open.add(dependency['pkg']);
      }
    }
    // Our own crates.
    if (package['source'] == null) continue;

    final name = package['name'] as String;
    final expression = package['license'] as String?;
    final directory = File(package['manifest_path'] as String).parent;
    final texts = [
      for (final file in directory.listSync())
        if (file is File &&
            isNeededLicence(file.uri.pathSegments.last, expression))
          _read(file.path),
    ];
    // Some crates name their licence, but don't have its text.
    if (texts.isEmpty) texts.add(_missingText(name, expression, apache));
    for (final text in texts) {
      licences.add(name, text);
    }
  }
}

String _missingText(String name, String? expression, String apache) {
  if (expression != null && expression.contains('Apache-2.0')) return apache;
  return switch (name) {
    // Flutter's list already has it as the Dart package of the same name.
    'flutter_rust_bridge' => 'See the other licence of this name.',
    'bitcoin_hashes' =>
      'CC0 1.0 Universal: dedicated to the public domain by its authors.\n'
          'https://creativecommons.org/publicdomain/zero/1.0/legalcode',
    _ => throw StateError('$name has no licence text: add it here.'),
  };
}

/// The licence that each group's project file (POM) names.
const _apacheGroups = [
  'androidx.',
  'com.getkeepsafe.relinker',
  'com.google.android.datatransport',
  'com.google.auto.value',
  'com.google.code.findbugs',
  'com.google.dagger',
  'com.google.errorprone',
  'com.google.firebase',
  'com.google.guava',
  'com.google.j2objc',
  'jakarta.inject',
  'javax.inject',
  'org.jetbrains',
  'org.jspecify',
];
const _googleGroups = ['com.android.billingclient', 'com.google.android.gms'];
const _googleText = '''
Copyright (c) Google LLC

Used under the Android Software Development Kit License:
https://developer.android.com/studio/terms.html
''';

Future<void> _addAndroidLibraries(Licences licences, String apache) async {
  final output = await _run(
    // In full: macOS looks for a relative path in the wrong directory.
    File('android/gradlew').absolute.path,
    ['--quiet', ':app:releaseLibraries'],
    directory: 'android',
  );
  final libraries = [
    for (final line in const LineSplitter().convert(output))
      if (line.startsWith('library ')) line.split(' ').skip(1).toList(),
  ];
  if (libraries.isEmpty) throw StateError('Gradle listed no libraries.');
  for (final [name, ...path] in libraries) {
    // Flutter's own licence covers its libraries.
    if (name.startsWith('io.flutter:')) continue;
    final archive = path.join(' ');
    final files = const LineSplitter().convert(
      await _run('unzip', ['-Z1', archive]),
    );
    Future<String> read(String file) => _run('unzip', ['-p', archive, file]);

    if (_apacheGroups.any(name.startsWith)) {
      licences.add(name, apache);
    } else if (_googleGroups.any(name.startsWith)) {
      licences.add(name, _googleText);
    } else if (name.startsWith('org.checkerframework:')) {
      licences.add(name, await read('META-INF/LICENSE.txt'));
    } else {
      throw StateError("$name is new: add its licence to this script's lists.");
    }
    if (name == 'androidx.camera:camera-core') {
      licences.add('libyuv', _read('licences/libyuv.txt'));
    }
    for (final file in files) {
      if (file.startsWith('META-INF/NOTICE')) {
        licences.add(name, await read(file));
      }
    }
    // What Google built into its closed libraries.
    if (files.contains('third_party_licenses.json')) {
      final index = jsonDecode(await read('third_party_licenses.json'))
          as Map<String, dynamic>;
      final texts = utf8.encode(await read('third_party_licenses.txt'));
      for (final MapEntry(:key, :value) in index.entries) {
        final {'start': int start, 'length': int length} =
            value as Map<String, dynamic>;
        licences.add(
          key,
          utf8.decode(texts.sublist(start, start + length)),
        );
      }
    }
  }
}

String _read(String path) =>
    File(path).readAsStringSync().replaceAll('\r\n', '\n');

Future<String> _run(
  String command,
  List<String> arguments, {
  String? directory,
}) async {
  final result = await Process.run(
    command,
    arguments,
    workingDirectory: directory,
    stdoutEncoding: utf8,
    stderrEncoding: utf8,
  );
  if (result.exitCode != 0) {
    throw ProcessException(
      command,
      arguments,
      '${result.stderr}',
      result.exitCode,
    );
  }
  return result.stdout as String;
}
