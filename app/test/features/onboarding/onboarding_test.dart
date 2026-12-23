import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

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
    repo = FakeVaultRepository(hasVault: false);
    biometrics = FakeBiometrics()..repository = repo;
    backup = FakeBackupService();
  });

  Future<void> start(WidgetTester tester) async =>
      container = await pumpVaultApp(
        tester,
        repo,
        biometrics,
        backup: backup,
      );

  Future<void> toCreate(WidgetTester tester) async {
    await start(tester);
    await tapText(tester, 'Next');
    await tapText(tester, 'Next');
    await tapText(tester, 'Get started');
  }

  Future<void> toPhrase(WidgetTester tester) async {
    await toCreate(tester);
    await enter(tester, 'passphrase', '839201');
    await enter(tester, 'confirm', '839201');
    await tapText(tester, 'Create vault');
  }

  Future<void> answer(WidgetTester tester, List<String> words) async {
    for (final (i, word) in words.indexed) {
      await enter(tester, 'word$i', word);
    }
    await tapText(tester, 'Continue');
  }

  Future<void> toBiometrics(WidgetTester tester) async {
    await toPhrase(tester);
    await tapText(tester, "I've written them down");
    await answer(tester, ['word2', 'word9', 'word24']);
  }

  testWidgets('three welcome screens, then create', (tester) async {
    await start(tester);
    expect(find.text('Encrypted on this phone'), findsOneWidget);
    await tapText(tester, 'Next');
    expect(find.text("We can't recover a lost PIN"), findsOneWidget);
    await tapText(tester, 'Next');
    expect(find.text('Backups stay encrypted'), findsOneWidget);
    await tapText(tester, 'Get started');
    expect(find.text('Create your vault'), findsOneWidget);
  });

  testWidgets('PIN: rejects short, weak and mismatched', (tester) async {
    await toCreate(tester);
    await enter(tester, 'passphrase', '12ab345');
    expect(find.text('Too short'), findsOneWidget, reason: 'digits only');
    await tapText(tester, 'Create vault');
    expect(find.text('Use at least 6 digits.'), findsOneWidget);

    await enter(tester, 'passphrase', '123456');
    expect(find.text('Easy to guess'), findsOneWidget);
    await tapText(tester, 'Create vault');
    expect(find.textContaining('That PIN is easy to guess'), findsOneWidget);

    await enter(tester, 'passphrase', '839201');
    expect(find.text('OK'), findsOneWidget);
    await enter(tester, 'confirm', '839202');
    await tapText(tester, 'Create vault');
    expect(find.text("The PINs don't match."), findsOneWidget);
    expect(repo.hasVault, isFalse);
  });

  testWidgets('passphrase: rejects short, weak and mismatched, then creates', (
    tester,
  ) async {
    await toCreate(tester);
    await tapText(tester, 'Passphrase');
    await enter(tester, 'passphrase', 'short');
    await tapText(tester, 'Create vault');
    expect(find.text('Use at least 8 characters.'), findsOneWidget);

    await enter(tester, 'passphrase', 'password');
    await tapText(tester, 'Create vault');
    expect(
      find.textContaining('That passphrase is easy to guess'),
      findsOneWidget,
    );

    await enter(tester, 'passphrase', 'violin copper maple dusk');
    expect(find.text('Strong'), findsOneWidget);
    await enter(tester, 'confirm', 'violin copper maple dawn');
    await tapText(tester, 'Create vault');
    expect(find.text("The passphrases don't match."), findsOneWidget);
    expect(repo.hasVault, isFalse);

    await enter(tester, 'confirm', 'violin copper maple dusk');
    await tapText(tester, 'Create vault');
    expect(repo.passphrase, 'violin copper maple dusk');
    expect(find.text('Recovery phrase'), findsOneWidget);
  });

  testWidgets('pattern: rejects short, weak and mismatched, then creates', (
    tester,
  ) async {
    await toCreate(tester);
    await tapText(tester, 'Pattern');
    final create = find.widgetWithText(FilledButton, 'Create vault');
    bool canCreate() => tester.widget<FilledButton>(create).onPressed != null;
    expect(canCreate(), isFalse);

    await drawPattern(tester, [0, 1, 2]);
    expect(
      find.text('Connect at least 6 dots.'),
      findsNWidgets(2),
      reason: 'hint and error',
    );
    await drawPattern(tester, [0, 4, 20, 24]);
    expect(find.textContaining('That pattern is easy'), findsOneWidget);

    await drawPattern(tester, [0, 13, 12, 11, 16, 17, 18]);
    expect(find.textContaining('Long slanted lines'), findsOneWidget);

    await drawPattern(tester, goodPattern);
    expect(find.text('Draw it again to confirm.'), findsOneWidget);
    await drawPattern(tester, goodPattern.sublist(1));
    expect(find.textContaining("The patterns don't match"), findsOneWidget);
    expect(canCreate(), isFalse);

    await tapText(tester, 'Start over');
    await drawPattern(tester, goodPattern);
    await drawPattern(tester, goodPattern);
    expect(find.text('Pattern confirmed.'), findsOneWidget);
    await tapText(tester, 'Create vault');
    expect(repo.passphrase, 'pattern5:bfgmlqr');

    // Relocking in the same run opens on the grid.
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    expect(find.text('Draw your pattern to unlock.'), findsOneWidget);
  });

  testWidgets('three words must match before continuing', (tester) async {
    await toPhrase(tester);
    expect(find.text('24. word24'), findsOneWidget);
    await tapText(tester, "I've written them down");
    expect(find.text('Word 2'), findsOneWidget);
    expect(find.text('Word 9'), findsOneWidget);
    expect(find.text('Word 24'), findsOneWidget);
    expect(find.textContaining('word24'), findsNothing);

    await answer(tester, ['word2', 'word8', 'word24']);
    expect(find.textContaining("Those words don't match"), findsOneWidget);
    expect(repo.phraseConfirmed, isFalse);

    await tapText(tester, 'Show the words again');
    expect(find.text('9. word9'), findsOneWidget);
    await tapText(tester, "I've written them down");
    await answer(tester, [' Word2', 'WORD9 ', 'word24']);
    expect(repo.phraseConfirmed, isTrue);
    expect(container.read(setupProvider), isA<SetupBiometrics>());
  });

  testWidgets('a failed save does not count as confirmed', (tester) async {
    await toPhrase(tester);
    await tapText(tester, "I've written them down");
    repo.failWrites = true;
    await answer(tester, ['word2', 'word9', 'word24']);
    expect(find.text('Something went wrong. Try again.'), findsOneWidget);
    expect(container.read(setupProvider), isA<SetupConfirmPhrase>());
  });

  testWidgets('picks three different random words, in order', (tester) async {
    final plain = ProviderContainer();
    addTearDown(plain.dispose);
    for (var i = 0; i < 50; i++) {
      final positions = plain.read(confirmPositionsProvider)(24);
      expect(positions.toSet().length, 3);
      expect(positions, orderedEquals([...positions]..sort()));
      expect(positions.every((p) => p >= 0 && p < 24), isTrue);
    }
  });

  testWidgets('biometrics: turning on enrols, then backup, then home', (
    tester,
  ) async {
    await toBiometrics(tester);
    expect(find.textContaining('not a decoy'), findsOneWidget);
    await tapText(tester, 'Turn on biometric unlock');
    expect(repo.platformKeyEnrolled, isTrue);
    expect(find.text('Encrypted backup'), findsOneWidget);

    // Declining Google's question stays here; "Not now" goes on.
    backup.agrees = false;
    await tapText(tester, 'Turn on backup');
    expect(find.text('Encrypted backup'), findsOneWidget);
    expect(find.textContaining('Backup is still off'), findsOneWidget);
    await tapText(tester, 'Not now');
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(repo.backup, isNull);
  });

  testWidgets('backup can be turned on during setup', (tester) async {
    await toBiometrics(tester);
    await tapText(tester, 'Not now');
    backup.signInFailure = BackupFailure.failed;
    await tapText(tester, 'Turn on backup');
    expect(find.textContaining("couldn't be turned on"), findsOneWidget);
    backup.signInFailure = null;
    await tapText(tester, 'Turn on backup');
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(repo.backup?.wifiOnly, isTrue);
    expect(repo.backup?.passphraseOpens, isFalse);
    expect(backup.schedules, [true]);
  });

  testWidgets('without Google Play services it says so', (tester) async {
    backup.available = false;
    await toBiometrics(tester);
    await tapText(tester, 'Not now');
    expect(find.textContaining('needs Google Play services'), findsOneWidget);
    expect(find.text('Turn on backup'), findsNothing);
    await tapText(tester, 'Open my vault');
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('biometrics: cancel stays, failure is shown, can be skipped', (
    tester,
  ) async {
    await toBiometrics(tester);
    biometrics.nextResult = BiometricResult.cancelled;
    await tapText(tester, 'Turn on biometric unlock');
    expect(container.read(setupProvider), isA<SetupBiometrics>());

    biometrics.nextResult = BiometricResult.failed;
    await tapText(tester, 'Turn on biometric unlock');
    expect(
      find.text('Biometric unlock could not be turned on.'),
      findsOneWidget,
    );
    await tapText(tester, 'Not now');
    expect(repo.platformKeyEnrolled, isFalse);
    expect(find.text('Encrypted backup'), findsOneWidget);
  });

  testWidgets('the biometric step is skipped on phones without them', (
    tester,
  ) async {
    biometrics.availabilityValue = BiometricAvailability.unavailable;
    await toBiometrics(tester);
    expect(container.read(setupProvider), isA<SetupBackup>());
  });

  testWidgets('locking before confirming leads to a new phrase', (
    tester,
  ) async {
    await toPhrase(tester);
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    expect(container.read(setupProvider), isNull);
    expect(find.textContaining('word1'), findsNothing);

    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
    expect(find.text('Finish saving your recovery phrase'), findsOneWidget);
    await tapText(tester, 'Show new recovery phrase');
    expect(find.text('1. fresh1'), findsOneWidget);
    await tapText(tester, "I've written them down");
    await answer(tester, ['fresh2', 'fresh9', 'fresh24']);
    expect(repo.phraseConfirmed, isTrue);
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
  });
}
