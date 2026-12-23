import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/backup/backup_service.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import '../../fake_backup_service.dart';
import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  const signIn = 'Continue with Google Drive';
  late FakeVaultRepository repo;
  late FakeBackupService backup;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201', hasVault: false);
    backup = FakeBackupService();
  });

  Future<void> start(WidgetTester tester) async {
    container = await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics(availabilityValue: BiometricAvailability.unavailable)
        ..repository = repo,
      backup: backup,
    );
    await tapText(tester, 'Restore from a backup');
  }

  Future<void> typeWords(WidgetTester tester) async {
    await enter(tester, 'recovery', repo.recoveryWords);
    await tapText(tester, 'Open backup');
  }

  Future<void> toConfirm(WidgetTester tester) async {
    await start(tester);
    await tapText(tester, signIn);
    await typeWords(tester);
    expect(find.text('12 items, 3.4 MB'), findsOneWidget);
  }

  Future<void> background(WidgetTester tester) async {
    for (final state in [
      'inactive',
      'hidden',
      'paused',
      'hidden',
      'inactive',
    ]) {
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
        'flutter/lifecycle',
        const StringCodec().encodeMessage('AppLifecycleState.$state'),
        (_) {},
      );
    }
    await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
      'flutter/lifecycle',
      const StringCodec().encodeMessage('AppLifecycleState.resumed'),
      (_) {},
    );
    await tester.pumpAndSettle();
  }

  testWidgets('with the recovery words, then a new PIN', (tester) async {
    await toConfirm(tester);
    await tapText(tester, 'Restore');
    expect(repo.restoredWithoutDamaged, isFalse);
    expect(
      find.text('Choose a new PIN, pattern or passphrase'),
      findsOneWidget,
    );
    await enter(tester, 'passphrase', '471082');
    await enter(tester, 'confirm', '471082');
    await tapText(tester, 'Save');
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(repo.passphrase, '471082');
    expect(backup.schedules, [false]);
  });

  testWidgets('with the PIN, if the backup allows it', (tester) async {
    await start(tester);
    await tapText(tester, signIn);
    await tapText(tester, 'Use my PIN, pattern or passphrase');
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Open backup');
    expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);

    repo.storedOpensWithPassphrase = true;
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Open backup');
    await tapText(tester, 'Restore');
    // Nothing more to choose.
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('closing the Google screen without permission', (tester) async {
    backup.agrees = false;
    await start(tester);
    await tapText(tester, signIn);
    expect(find.textContaining("wasn't allowed"), findsOneWidget);
    backup.agrees = true;
    await tapText(tester, signIn);
    expect(find.textContaining("wasn't allowed"), findsNothing);
    expect(find.byKey(const Key('recovery')), findsOneWidget);
  });

  testWidgets('wrong words', (tester) async {
    await start(tester);
    await tapText(tester, signIn);
    await enter(tester, 'recovery', FakeVaultRepository.fakeWords('other'));
    await tapText(tester, 'Open backup');
    expect(find.textContaining("don't open a backup"), findsOneWidget);
  });

  testWidgets('no backup in this account: another one can be used', (
    tester,
  ) async {
    backup.failures.add(BackupFailure.notFound);
    await start(tester);
    await tapText(tester, signIn);
    expect(find.text('That Google account has no backup.'), findsOneWidget);
    await tapText(tester, 'Use another account');
    expect(backup.signIns, [false, true]);
    expect(find.byKey(const Key('recovery')), findsOneWidget);
  });

  testWidgets('a lost connection can be retried', (tester) async {
    await toConfirm(tester);
    backup.failures.add(BackupFailure.unavailable);
    await tapText(tester, 'Restore');
    expect(find.textContaining("can't be reached"), findsOneWidget);
    await tapText(tester, 'Restore');
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
  });

  testWidgets('damaged items are left out only if the user agrees', (
    tester,
  ) async {
    backup.damaged = 3;
    await toConfirm(tester);
    await tapText(tester, 'Restore');
    expect(find.text('3 items are damaged'), findsOneWidget);
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
    await tapText(tester, 'Restore the rest');
    expect(repo.restoredWithoutDamaged, isTrue);
  });

  testWidgets('leaving the app stops it and drops the key', (tester) async {
    await toConfirm(tester);
    expect(repo.isRestoring, isTrue);
    backup.downloadGate = Completer<void>();
    await tester.tap(find.text('Restore'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Downloading and checking'), findsOneWidget);

    await background(tester);
    expect(repo.isRestoring, isFalse);
    expect(backup.cancels, greaterThan(0));
    expect(find.textContaining('because you left the app'), findsOneWidget);
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());

    backup
      ..downloadGate = null
      ..failures.clear();
    await typeWords(tester);
    await tapText(tester, 'Restore');
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
  });

  testWidgets('going back drops the key', (tester) async {
    await toConfirm(tester);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Encrypted on this phone'), findsOneWidget);
    expect(repo.isRestoring, isFalse);
  });

  testWidgets('a full phone is reported', (tester) async {
    await toConfirm(tester);
    repo.failWrites = true;
    await tapText(tester, 'Restore');
    expect(find.textContaining("Couldn't read or write"), findsOneWidget);
  });

  testWidgets('without Google Play services it says so', (tester) async {
    backup.available = false;
    await start(tester);
    expect(find.textContaining('needs Google Play services'), findsOneWidget);
    final button = find.widgetWithText(FilledButton, signIn);
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
  });
}
