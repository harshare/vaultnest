import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/crash_reports/crash_reports.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_repository.dart';

import '../../fake_biometrics.dart';
import '../../fake_crash_reports.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

/// What a release build's stack trace looks like.
const _release = '''
Warning: This VM has been configured to produce stack traces that violate the Dart standard.
*** *** *** *** *** *** *** *** *** *** *** *** *** *** *** ***
pid: 12345, tid: 12399, name 1.ui
os: android arch: arm64 comp: yes sim: no
build_id: 'cb2b6a2a4d1a5f0e3d1a5f0e3d1a5f0e'
isolate_dso_base: 7f7206858000, vm_dso_base: 0
isolate_instructions: 7f720688c000, vm_instructions: 0
    #00 abs 00007f72068bfa7e virt 0000000000067a7e _kDartSnapshotText+0x33a7e
<asynchronous suspension>''';

Future<void> openVault(WidgetTester tester, FakeCrashReports crashes) async {
  final repository = FakeVaultRepository();
  final biometrics = FakeBiometrics()..repository = repository;
  final container =
      await pumpVaultApp(tester, repository, biometrics, crashes: crashes);
  await container
      .read(vaultControllerProvider.notifier)
      .unlock(repository.passphrase);
  await tester.pumpAndSettle();
}

void main() {
  group('a report', () {
    test('never has what an error says', () {
      final errors = <Object>[
        const VaultException(VaultError.storage),
        PanicException('passport.pdf'),
        PlatformException(code: 'passport.pdf', message: 'passport.pdf'),
        FlutterError('passport.pdf'),
        ArgumentError.value('passport.pdf'),
        StateError('passport.pdf'),
        RangeError('passport.pdf'),
        const FormatException('passport.pdf', 'passport.pdf'),
        Exception('passport.pdf'),
        'passport.pdf',
      ];
      for (final error in errors) {
        expect(errorKind(error), isNot(contains('passport')));
        expect(errorKind(error), isNotEmpty);
      }
      expect(errorKind(errors.first), 'VaultException storage');
    });

    test('has the addresses of a release build', () {
      final places = codePlaces(StackTrace.fromString(_release)).split('\n');
      expect(places, hasLength(6));
      expect(places.last, endsWith('_kDartSnapshotText+0x33a7e'));
      expect(places.join(), isNot(contains('12345')));
    });

    test('has only lines that are places in the code', () {
      final places = codePlaces(
        StackTrace.fromString('''
passport.pdf
#0      Foo.bar.<anonymous closure> (package:vault/src/foo.dart:12:3)
#1      passport.pdf
#2      main (file:///home/someone/passport.dart:1:1)
build_id: 'passport'
#00 abs 12 virt 12 passport.pdf
<asynchronous suspension>
#3      List.[] (dart:core-patch/array.dart:1:2)
#4      _run (dart:async/zone.dart:1399:13)'''),
      );
      expect(places.split('\n'), [
        '#0      Foo.bar.<anonymous closure> (package:vault/src/foo.dart:12:3)',
        '#3      List.[] (dart:core-patch/array.dart:1:2)',
        '#4      _run (dart:async/zone.dart:1399:13)',
      ]);
      expect(codePlaces(null), isEmpty);
    });

    test('of a real stack trace says where it was', () {
      final stack = StackTrace.current;
      expect(codePlaces(stack), contains('dart:'));
      expect(codePlaces(stack), contains('package:'));
    });

    testWidgets('is kept once, and a few per run', (tester) async {
      final recorded = <Object?>[];
      const channel = MethodChannel('vaultberry/crashes');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (call) async => recorded.add(call.arguments),
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      for (final kind in <Object>[
        StateError('a'),
        StateError('b'),
        TypeError(),
        ArgumentError('a'),
        RangeError('a'),
        UnsupportedError('a'),
        const FormatException('a'),
      ]) {
        await CrashReports().record(kind, null);
      }
      expect(recorded, [
        'StateError',
        'TypeError',
        'ArgumentError',
        'RangeError',
        'UnsupportedError',
      ]);
    });
  });

  testWidgets('reports are off until turned on, and shown in full',
      (tester) async {
    final crashes = FakeCrashReports();
    await openVault(tester, crashes);
    await tapInMenu(tester, 'Crash reports');
    expect(tester.widget<Switch>(find.byType(Switch)).value, isFalse);
    expect(find.text('No reports so far.'), findsNothing);

    await tapText(tester, 'Keep crash reports on this phone');
    expect(crashes.on, isTrue);
    await tester.scrollUntilVisible(find.text('No reports so far.'), 100);

    crashes.kept = ['2026-12-23\nDart\nStateError'];
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.textContaining('On. Notes where'), findsOneWidget);
    await tapText(tester, 'Crash reports');
    await tapText(tester, 'Share reports');
    expect(find.text(crashes.kept.single), findsOneWidget);
    expect(crashes.shares, 1);

    await tapText(tester, 'Delete reports');
    expect(crashes.kept, isEmpty);
    expect(crashes.on, isTrue);
  });

  testWidgets('turning reports off deletes them', (tester) async {
    final crashes = FakeCrashReports()
      ..on = true
      ..kept = ['a report'];
    await openVault(tester, crashes);
    await tapInMenu(tester, 'Crash reports');
    await tapText(tester, 'Keep crash reports on this phone');
    expect(crashes.kept, isEmpty);
    expect(find.text('a report'), findsNothing);
  });
}
