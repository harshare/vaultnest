import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_screen.dart';
import 'package:vault/src/rust/api/vault.dart';

import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

BackupStatus _backup({BackupProblem? problem, bool deleting = false}) =>
    BackupStatus(
      wifiOnly: true,
      passphraseOpens: false,
      lastBackup: 1766300000,
      size: 1000,
      pending: false,
      deleting: deleting,
      problem: problem,
    );

void main() {
  late FakeVaultRepository repo;

  setUp(() => repo = FakeVaultRepository(passphrase: '839201'));

  Future<void> open(WidgetTester tester, {bool? disguised = false}) async {
    await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics()..repository = repo,
      disguised: disguised,
    );
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
  }

  List<String?> titles(WidgetTester tester) => [
        for (final tile in tester.widgetList<ListTile>(find.byType(ListTile)))
          (tile.title! as Text).data,
      ];

  void expectDescriptions(WidgetTester tester) {
    for (final tile in tester.widgetList<ListTile>(find.byType(ListTile))) {
      expect(tile.subtitle, isNotNull, reason: (tile.title! as Text).data);
    }
  }

  testWidgets('home has the content, each with a description', (tester) async {
    await open(tester);
    expect(titles(tester), [
      'Photos & videos',
      'Albums & files',
      'Camera',
      'Documents',
    ]);
    expectDescriptions(tester);
  });

  testWidgets(
    'the iPhone app offers and advertises only what it can do',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 5400);
      addTearDown(tester.view.reset);
      await open(tester, disguised: null);
      expect(titles(tester), [
        'Photos & videos',
        'Albums & files',
        'Camera',
        'Documents',
      ]);
      await tapText(tester, 'Photos & videos');
      expect(find.byTooltip('Camera'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tapText(tester, 'Documents');
      await tester.tap(find.text('Add'));
      await tester.pumpAndSettle();
      expect(find.text('Choose photos'), findsOneWidget);
      expect(find.text('Scan'), findsOneWidget);
      await tester.tapAt(const Offset(10, 10)); // closes the sheet
      await tester.pumpAndSettle();
      await tester.pageBack();
      await tester.pumpAndSettle();

      await tester.tap(find.byTooltip('Menu'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Google Play'), findsNothing);
      await tapText(tester, 'Pro');
      expect(find.text('Safe copies'), findsOneWidget);
      expect(find.text('Expiry reminders'), findsOneWidget);
      expect(find.textContaining('Backup, restore'), findsOneWidget);
      expect(find.textContaining('are off in a vault'), findsOneWidget);
      expect(find.text('Camera inside the vault'), findsOneWidget);
      for (final missing in ['Calculator', 'widget']) {
        expect(find.textContaining(missing), findsNothing, reason: missing);
      }
      expect(find.textContaining('Google Play'), findsNothing);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('the menu has everything else, described, and goes back home', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 5400);
    addTearDown(tester.view.reset);
    await open(tester);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(titles(tester), [
      'Pro',
      'Encrypted backup',
      'Biometric unlock',
      'Change PIN, pattern or passphrase',
      'Get new recovery words',
      'Decoy vault',
      'Calculator disguise',
      'Crash reports',
      'Privacy policy',
      'Licences',
    ]);
    expectDescriptions(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('a stuck backup shows on home and opens the backup screen', (
    tester,
  ) async {
    repo.backup = _backup(problem: BackupProblem.signIn);
    await open(tester);
    await tapText(tester, 'Backup needs your attention');
    expect(find.byType(BackupScreen), findsOneWidget);
  });

  testWidgets('a backup that works or is being deleted does not', (
    tester,
  ) async {
    const notice = 'Backup needs your attention';
    repo.backup = _backup();
    await open(tester);
    expect(find.text(notice), findsNothing);

    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    repo.backup = _backup(problem: BackupProblem.failed, deleting: true);
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
    expect(find.text(notice), findsNothing);
  });
}
