import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_format.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_backup_service.dart';
import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

BackupStatus on({
  bool wifiOnly = true,
  bool passphraseOpens = false,
  int? lastBackup = 1766300000,
  int? lastChecked,
  bool pending = false,
  BackupProblem? problem,
}) =>
    BackupStatus(
      wifiOnly: wifiOnly,
      passphraseOpens: passphraseOpens,
      lastBackup: lastBackup,
      lastChecked: lastChecked,
      size: 1400000000,
      pending: pending,
      deleting: false,
      problem: problem,
    );

void main() {
  late FakeVaultRepository repo;
  late FakeBackupService backup;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    backup = FakeBackupService();
  });

  Future<void> open(WidgetTester tester) async {
    container = await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics(availabilityValue: BiometricAvailability.unavailable)
        ..repository = repo,
      backup: backup,
    );
    backup.autoLockSuspended = () =>
        container.read(vaultControllerProvider.notifier).autoLockSuspended;
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
    await tapInMenu(tester, 'Encrypted backup');
  }

  Future<void> toggle(WidgetTester tester, String label) async {
    await tester.tap(find.widgetWithText(SwitchListTile, label));
    await tester.pumpAndSettle();
  }

  testWidgets('off, then turned on', (tester) async {
    await open(tester);
    expect(find.textContaining('24 recovery words'), findsOneWidget);
    await tapText(tester, 'Turn on backup');
    expect(backup.suspendedWhileAway, [true]);
    expect(repo.backupCalls, ['enable']);
    expect(backup.schedules, [true]);
    expect(find.text('Back up now'), findsOneWidget);
    expect(find.text('None yet'), findsOneWidget);
    expect(find.textContaining('over Wi-Fi'), findsOneWidget);
  });

  testWidgets('declining or failing to sign in leaves it off', (tester) async {
    backup.agrees = false;
    await open(tester);
    await tapText(tester, 'Turn on backup');
    expect(repo.backup, isNull);
    expect(find.text('Turn on backup'), findsOneWidget);
    expect(find.textContaining('Backup is still off'), findsOneWidget);

    backup.signInFailure = BackupFailure.failed;
    await tapText(tester, 'Turn on backup');
    expect(find.textContaining("didn't work"), findsOneWidget);
    expect(repo.backup, isNull);
  });

  testWidgets('shows the last backup and backs up now', (tester) async {
    repo.backup = on();
    await open(tester);
    expect(find.text('1.4 GB'), findsOneWidget);
    expect(find.textContaining('waiting'), findsNothing);
    await tapText(tester, 'Back up now');
    expect(repo.backupCalls, ['prepare']);
    expect(backup.schedules, [true]);

    backup.progress.add(0.25);
    await tester.pumpAndSettle();
    final bar = find.byType(LinearProgressIndicator);
    expect(tester.widget<LinearProgressIndicator>(bar).value, 0.25);
    repo.backup = on();
    backup.progress.add(null);
    await tester.pumpAndSettle();
    expect(bar, findsNothing);
    expect(find.textContaining('waiting'), findsNothing);
  });

  testWidgets('a check without changes keeps the date of the backup', (
    tester,
  ) async {
    const day = 24 * 60 * 60;
    repo.backup = on(lastChecked: 1766300000 + 3 * day);
    await open(tester);
    final context = tester.element(find.text('Last backup'));
    final made = formatBackupTime(context, 1766300000);
    final checked = formatBackupTime(context, 1766300000 + 3 * day);
    expect(
      find.text('$made\nChecked $checked: nothing new to back up'),
      findsOneWidget,
    );

    // Something new since: the check no longer says anything.
    repo.backup = on(lastChecked: 1766300000 + 3 * day, pending: true);
    container.invalidate(backupStatusProvider);
    await tester.pumpAndSettle();
    expect(find.text(made), findsOneWidget);
  });

  testWidgets('settings', (tester) async {
    repo.backup = on();
    await open(tester);
    await toggle(tester, 'Only on Wi-Fi');
    expect(repo.backup?.wifiOnly, isFalse);

    // The PIN is let in only after a warning.
    await toggle(tester, 'PIN can open the backup');
    expect(find.textContaining('in days'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(repo.backup?.passphraseOpens, isFalse);
    // And only when it is entered.
    await toggle(tester, 'PIN can open the backup');
    Future<void> enter(String secret) async {
      await tester.enterText(find.byKey(const Key('passphrase')), secret);
      await tester.ensureVisible(find.text('Allow'));
      await tester.tap(find.text('Allow'));
      await tester.pumpAndSettle();
    }

    await enter('something else');
    expect(find.textContaining('Wrong PIN'), findsOneWidget);
    expect(repo.backup?.passphraseOpens, isFalse);
    await enter(repo.passphrase);
    expect(repo.backup?.passphraseOpens, isTrue);
    await toggle(tester, 'PIN can open the backup');
    expect(repo.backup?.passphraseOpens, isFalse);
    expect(repo.backup?.wifiOnly, isFalse);
    expect(backup.schedules, [false, false, false]);
  });

  testWidgets('turning off asks first, then deletes', (tester) async {
    repo.backup = on();
    await open(tester);
    await tapText(tester, 'Turn off and delete backup');
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(repo.backupCalls, isEmpty);
    await tapText(tester, 'Turn off and delete backup');
    await tester.tap(find.text('Turn off and delete'));
    await tester.pumpAndSettle();
    expect(repo.backupCalls, ['disable']);
    expect(backup.schedules, [true]);
    expect(find.textContaining('being deleted'), findsOneWidget);
    expect(find.text('Turn on backup'), findsOneWidget);
  });

  testWidgets('problems say what to do', (tester) async {
    repo.backup = on(problem: BackupProblem.signIn);
    await open(tester);
    backup.agrees = false;
    await tapText(tester, 'Sign in');
    expect(find.textContaining('still paused'), findsOneWidget);
    expect(backup.schedules, isEmpty);
    backup.agrees = true;
    await tapText(tester, 'Sign in');
    expect(find.textContaining('still paused'), findsNothing);
    expect(backup.signIns, [false, false]);
    expect(backup.schedules, [true]);

    Future<void> show(BackupProblem problem) async {
      repo.backup = on(problem: problem);
      container.invalidate(backupStatusProvider);
      await tester.pumpAndSettle();
    }

    await show(BackupProblem.otherPhone);
    final now = find.widgetWithText(FilledButton, 'Back up now');
    expect(tester.widget<FilledButton>(now).onPressed, isNull);
    await tapText(tester, 'Use this phone');
    await tester.tap(find.text('Use this phone').last);
    await tester.pumpAndSettle();
    expect(repo.backupCalls, ['takeOver']);

    await show(BackupProblem.rolledBack);
    expect(find.textContaining('Google account'), findsOneWidget);
    await tapText(tester, 'OK');
    expect(repo.backupCalls.last, 'dismiss');

    await show(BackupProblem.storageFull);
    expect(find.textContaining('storage is full'), findsOneWidget);
    await show(BackupProblem.damaged);
    expect(find.textContaining('last good backup is kept'), findsOneWidget);
  });

  testWidgets('locking uploads what changed', (tester) async {
    await open(tester);
    expect(backup.schedules, isEmpty);
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    expect(backup.schedules, [false]);
  });

  test('sizes', () {
    expect(formatSize(0), '0.0 kB');
    expect(formatSize(12345), '12 kB');
    expect(formatSize(3400000), '3.4 MB');
    expect(formatSize(999999), '1.0 MB');
    expect(formatSize(1400000000), '1.4 GB');
  });
}
