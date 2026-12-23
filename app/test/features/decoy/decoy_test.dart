import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/rust/api/vault.dart';

import '../../fake_backup_service.dart';
import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeBiometrics biometrics;
  late FakeBackupService backup;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    biometrics = FakeBiometrics()..repository = repo;
    backup = FakeBackupService();
  });

  Future<void> start(WidgetTester tester) async {
    tester.view.physicalSize = const Size(1080, 3000);
    addTearDown(tester.view.reset);
    container = await pumpVaultApp(
      tester,
      repo,
      biometrics,
      backup: backup,
      disguised: false,
    );
  }

  Future<void> unlock(WidgetTester tester, String pin) async {
    await enter(tester, 'passphrase', pin);
    await tapText(tester, 'Unlock');
  }

  Future<void> lock(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
  }

  Future<void> choose(WidgetTester tester, String pin) async {
    await enter(tester, 'passphrase', pin);
    await enter(tester, 'confirm', pin);
    await tapText(tester, 'Create decoy vault');
  }

  Future<void> toChoosing(WidgetTester tester) async {
    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Set up a decoy vault');
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Continue');
  }

  Future<void> openMenu(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
  }

  List<String> texts(WidgetTester tester) => [
        for (final text in tester.widgetList<Text>(find.byType(Text)))
          if (text.data case final data?) data,
      ];

  testWidgets('sets one up, shows its words once and opens it', (tester) async {
    await start(tester);
    await unlock(tester, '839201');
    await toChoosing(tester);
    await choose(tester, '471082');
    expect(find.text("Decoy's recovery phrase"), findsOneWidget);
    expect(find.text('1. decoya'), findsOneWidget);
    await tapText(tester, 'Done');
    expect(container.read(setupProvider), isNull);
    expect(repo.currentVaultId, 'v1', reason: 'still in the own vault');
    await openMenu(tester);
    expect(
      find.descendant(
        of: find.widgetWithText(ListTile, 'Decoy vault'),
        matching: find.textContaining('On. '),
      ),
      findsOneWidget,
    );

    await lock(tester);
    await unlock(tester, '471082');
    expect(repo.currentVaultId, 'decoy');
    expect(find.text('Photos & videos'), findsOneWidget, reason: 'no setup');
  });

  testWidgets('the decoy shows exactly what a vault without one shows', (
    tester,
  ) async {
    await start(tester);
    await unlock(tester, '839201');
    final homeBefore = texts(tester);
    await openMenu(tester);
    final menuBefore = texts(tester);
    await tapText(tester, 'Decoy vault');
    final screenBefore = texts(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    await lock(tester);

    repo.decoyPassphrase = '471082';
    await unlock(tester, '471082');
    expect(repo.currentVaultId, 'decoy');
    expect(texts(tester), homeBefore);
    await openMenu(tester);
    expect(texts(tester), menuBefore);
    await tapText(tester, 'Decoy vault');
    expect(texts(tester), screenBefore);
  });

  testWidgets('a PIN that is taken gets the same message in every vault', (
    tester,
  ) async {
    await start(tester);
    await unlock(tester, '839201');
    await toChoosing(tester);
    await choose(tester, '839201');
    expect(
      find.text('Choose a different PIN, pattern or passphrase.'),
      findsOneWidget,
    );
    expect(repo.decoyPassphrase, isNull);
    // And another one can be tried right away.
    await choose(tester, '471082');
    expect(repo.decoyPassphrase, '471082');
  });

  testWidgets('needs the current PIN', (tester) async {
    await start(tester);
    await unlock(tester, '839201');
    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Set up a decoy vault');
    await enter(tester, 'passphrase', '111111');
    await tapText(tester, 'Continue');
    expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);
    expect(find.text('Create decoy vault'), findsNothing);
  });

  testWidgets('turns biometrics off and keeps them off in this vault', (
    tester,
  ) async {
    await start(tester);
    await unlock(tester, '839201');
    biometrics.enabled = true;
    repo.platformKeyEnrolled = true;
    await toChoosing(tester);
    await choose(tester, '471082');
    expect(biometrics.enabled, isFalse);
    await tapText(tester, 'Done');
    await openMenu(tester);
    final tile = find.widgetWithText(SwitchListTile, 'Biometric unlock');
    expect(tester.widget<SwitchListTile>(tile).onChanged, isNull);

    await lock(tester);
    await unlock(tester, '471082');
    await openMenu(tester);
    expect(tester.widget<SwitchListTile>(tile).onChanged, isNotNull);
    expect(find.textContaining('has a decoy'), findsNothing);
  });

  testWidgets('deletes it, its biometrics and its backup, after asking', (
    tester,
  ) async {
    repo.decoyPassphrase = '471082';
    await start(tester);
    await unlock(tester, '839201');
    biometrics.enabled = true; // turned on in the decoy
    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Delete the decoy vault');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(repo.decoyPassphrase, '471082');

    await tapText(tester, 'Delete the decoy vault');
    await tester.tap(find.text('Delete'));
    await tester.pumpAndSettle();
    expect(repo.decoyPassphrase, isNull);
    expect(biometrics.enabled, isFalse);
    expect(backup.schedules, isNotEmpty);
    expect(find.text('Set up a decoy vault'), findsOneWidget);
    expect(repo.isUnlocked, isTrue);
  });

  testWidgets("another vault's upload is not shown", (tester) async {
    BackupStatus status({required bool pending}) => BackupStatus(
          wifiOnly: true,
          passphraseOpens: false,
          lastBackup: 1766300000,
          size: 1000,
          pending: pending,
          deleting: false,
        );
    repo.backup = status(pending: false);
    await start(tester);
    await unlock(tester, '839201');
    await tapInMenu(tester, 'Encrypted backup');
    backup.progress.add(0.5);
    await tester.pumpAndSettle();
    expect(find.byType(LinearProgressIndicator), findsNothing);
  });
}
