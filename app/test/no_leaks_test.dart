import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/silence_logs.dart';
import 'package:vault/src/vault/vault_repository.dart';

/// Nothing may reach the system log, or leave the phone through Android's own
/// backup.
void main() {
  /// `file:line` for every line of code that matches.
  List<String> uses(String directory, String extension, RegExp pattern) => [
        for (final file in Directory(directory).listSync(recursive: true))
          if (file is File &&
              file.path.endsWith(extension) &&
              !file.path.contains('frb_generated'))
            for (final (i, line) in file.readAsLinesSync().indexed)
              if (!line.trimLeft().startsWith('//') && pattern.hasMatch(line))
                '${file.path}:${i + 1}',
      ];

  test('no code writes to a log', () {
    final dart = RegExp(r'\b(print|debugPrint|debugPrintStack|log)\(');
    expect(dart.hasMatch("  print('name');"), isTrue);
    expect(uses('lib', '.dart', dart), isEmpty);

    final kotlin = RegExp(r'\bLog\.|\bprint(ln)?\(|printStackTrace|Timber');
    expect(kotlin.hasMatch('Log.d("", name)'), isTrue);
    expect(uses('android/app/src/main/kotlin', '.kt', kotlin), isEmpty);

    final rust = RegExp(
      r'\be?print(ln)?!|\bdbg!|\blog::|tracing|android_logger'
      '|setup_default_user_utils|setup_log|ThrowRuntimeEx|LogError',
    );
    expect(rust.hasMatch('println!("{name}")'), isTrue);
    for (final crate in ['rust/src', '../core/src', '../scan/src']) {
      expect(uses(crate, '.rs', rust), isEmpty);
    }
  });

  test('a release build prints nothing, whatever goes wrong', () {
    final print = debugPrint;
    final onError = FlutterError.onError;
    final platformOnError = PlatformDispatcher.instance.onError;
    addTearDown(() {
      debugPrint = print;
      FlutterError.onError = onError;
      PlatformDispatcher.instance.onError = platformOnError;
    });
    silenceLogs();
    expect(
      () {
        debugPrint('name');
        FlutterError.reportError(
          FlutterErrorDetails(exception: Exception('name')),
        );
      },
      prints(isEmpty),
    );
    final handled = PlatformDispatcher.instance.onError!(
      Exception('name'),
      StackTrace.empty,
    );
    expect(handled, isTrue);
  });

  test('what a panic in Rust says is dropped', () async {
    await expectLater(
      guardBridgeCall<void>(Future.error(PanicException('passport.pdf'))),
      throwsA(
        isA<VaultException>()
            .having((e) => e.code, 'code', VaultError.internal)
            .having((e) => '$e', 'text', isNot(contains('passport'))),
      ),
    );
    await expectLater(
      guardBridgeCall<void>(Future.error(VaultError.locked)),
      throwsA(
        isA<VaultException>().having((e) => e.code, 'code', VaultError.locked),
      ),
    );
  });

  test("Android's own backup and phone transfer get nothing", () {
    const main = 'android/app/src/main';
    final manifest = File('$main/AndroidManifest.xml').readAsStringSync();
    expect(manifest, contains('android:allowBackup="false"'));
    const domains = {
      'root', 'file', 'database', 'sharedpref', 'external', //
      'device_root', 'device_file', 'device_database', 'device_sharedpref',
    };
    void excludesAll(String rules) {
      final excluded = RegExp('<exclude domain="([a-z_]+)" path="." />')
          .allMatches(rules)
          .map((m) => m[1]);
      expect(excluded.toSet(), domains);
      expect(rules, isNot(contains('<include')));
    }

    String resource(String attribute) {
      final name = RegExp('android:$attribute="@xml/([a-z_]+)"')
          .firstMatch(manifest)![1];
      return File('$main/res/xml/$name.xml').readAsStringSync();
    }

    excludesAll(resource('fullBackupContent'));
    final rules = resource('dataExtractionRules');
    for (final mode in ['cloud-backup', 'device-transfer']) {
      final section = RegExp('<$mode>(.*)</$mode>', dotAll: true);
      excludesAll(section.firstMatch(rules)![1]!);
    }
  });

  test('other apps cannot open a screen of their choice', () {
    final manifest = File('android/app/src/main/AndroidManifest.xml')
        .readAsStringSync()
        .replaceAll(RegExp(r'\s+'), ' ');
    expect(
      manifest,
      contains(
        'android:name="flutter_deeplinking_enabled" android:value="false"',
      ),
    );
  });
}
