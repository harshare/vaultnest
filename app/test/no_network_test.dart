import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Nothing outside backup may use the network, and nothing that phones home
/// may become a dependency. The Rust side of this is
/// `scan/tests/no_network.rs`.
void main() {
  List<File> sources(String directory, String extension) => [
        for (final entry in Directory(directory).listSync(recursive: true))
          if (entry is File && entry.path.endsWith(extension)) entry,
      ];

  /// `file: line` for every line that matches.
  List<String> uses(Iterable<File> files, RegExp pattern) => [
        for (final file in files)
          for (final (i, line) in file.readAsLinesSync().indexed)
            if (pattern.hasMatch(line)) '${file.path}:${i + 1}: $line',
      ];

  test('Dart code never opens a connection', () {
    final files = sources('lib', '.dart');
    expect(files.length, greaterThan(40));
    final network = RegExp(
      r'\b(HttpClient|HttpServer|HttpOverrides|WebSocket|RawSocket|Socket'
      '|ServerSocket|SecureSocket|RawSecureSocket|RawDatagramSocket'
      r'|InternetAddress|NetworkImage|NetworkAssetBundle)\b'
      r'|Image\.network|package:(http|dio|web_socket|grpc|firebase|google_)',
    );
    expect(network.hasMatch('final client = HttpClient();'), isTrue);
    expect(uses(files, network), isEmpty);
  });

  test('only the backup code uses the network on Android', () {
    const backup = {
      'Backup.kt',
      'BackupWorker.kt',
      'DriveAccess.kt',
      'DriveRemote.kt',
    };
    final files = sources('android/app/src/main/kotlin', '.kt');
    bool isBackup(File file) => backup.contains(file.uri.pathSegments.last);
    expect(files.where(isBackup), hasLength(backup.length));
    final network = RegExp(
      r'\bjava\.net\b|javax\.net|\bandroid\.net\.(?!Uri\b)|okhttp|\bSocket\b'
      '|URLConnection|openConnection|DownloadManager|WebView'
      r'|com\.google\.(android\.gms|mlkit|firebase)',
    );
    expect(uses(files.where(isBackup), network), isNotEmpty);
    expect(uses(files.where((f) => !isBackup(f)), network), isEmpty);
  });

  test('only the backup code uses the network on iOS', () {
    const backup = {
      'Backup.swift',
      'DriveAccess.swift',
      'DriveRemote.swift',
      // Answers in place of the network, in debug builds only.
      'FakeDrive.swift',
    };
    final files = sources('ios/Runner', '.swift');
    expect(files.length, greaterThan(5));
    final network = RegExp(
      r'\bURL(Session|Connection|Request|Protocol)\b|\bNW[A-Z]\w+'
      r'|\bCF(Socket|HTTP|Stream)\w*|\bimport (Network|WebKit|CFNetwork)\b'
      r'|\bsocket\(|WKWebView|ASWebAuthentication|SFSafariViewController|contentsOf: URL\(string',
    );
    expect(network.hasMatch('URLSession.shared'), isTrue);
    bool isBackup(File file) => backup.contains(file.uri.pathSegments.last);
    expect(files.where(isBackup), hasLength(backup.length));
    expect(uses(files.where(isBackup), network), isNotEmpty);
    expect(uses(files.where((f) => !isBackup(f)), network), isEmpty);
    final standIn = File('ios/Runner/FakeDrive.swift').readAsStringSync();
    expect(standIn, startsWith('#if DEBUG'));
    expect(standIn.trimRight(), endsWith('#endif'));
  });

  test('no dependency phones home', () {
    // ML Kit sends usage data to Google, which is why the scanner and the
    // text recognition are our own.
    final tracking = RegExp(
      'mlkit|ml-kit|ml_kit|firebase|crashlytics|analytics|datatransport'
      '|play-services-(?!auth)|sentry|bugsnag|appsflyer|adjust|admob'
      r'|facebook|amplitude|mixpanel|^\s+(http|dio|web_socket_channel):',
      caseSensitive: false,
    );
    expect(tracking.hasMatch('  google_mlkit_document_scanner: 1.0'), isTrue);
    final files = [
      File('pubspec.yaml'),
      File('android/app/build.gradle.kts'),
      File('android/build.gradle.kts'),
      File('android/settings.gradle.kts'),
    ];
    // Comments, and the lines that keep such a library out, name it as well.
    final harmless = RegExp(r'^\S+:\d+: *(//|exclude\(group = [^)]*\)$)');
    final mentions = [
      for (final use in uses(files, tracking))
        if (!harmless.hasMatch(use)) use,
    ];
    expect(mentions, isEmpty);
    // What comes along with the packages. The first-party `http` package may
    // be there for tools, but nothing that tracks.
    final locked = File('pubspec.lock');
    expect(
      uses(
        [locked],
        RegExp('mlkit|ml_kit|firebase|analytics|crashlytics|sentry'),
      ),
      isEmpty,
    );
  });

  test("Google Play's billing library can't report how it is used", () {
    final manifest = File('android/app/src/main/AndroidManifest.xml');
    expect(
      manifest.readAsStringSync().replaceAll(RegExp(r'\s+'), ' '),
      contains(
        'TransportBackendDiscovery" tools:node="remove" />',
      ),
    );
  });
}
