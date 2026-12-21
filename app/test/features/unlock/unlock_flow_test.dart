import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/onboarding/setup.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/secret_text_field.dart';
import 'package:vault/src/rust/api/vault.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeBiometrics biometrics;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    biometrics = FakeBiometrics()..repository = repo;
  });

  Future<void> start(WidgetTester tester) async =>
      container = await pumpVaultApp(tester, repo, biometrics);

  Future<void> tryPin(WidgetTester tester, String pin) async {
    await enter(tester, 'passphrase', pin);
    await tapText(tester, 'Unlock');
  }

  testWidgets('wrong PIN, then right: the home screen reports the attempts', (
    tester,
  ) async {
    await start(tester);
    await tryPin(tester, '111111');
    expect(find.text('Wrong PIN or passphrase.'), findsOneWidget);
    await tryPin(tester, '222222');
    await tryPin(tester, '839201');
    expect(find.text('2 wrong unlock attempts'), findsOneWidget);
    await tester.tap(find.byTooltip('Dismiss'));
    await tester.pumpAndSettle();
    expect(find.textContaining('wrong unlock'), findsNothing);
  });

  testWidgets('no notice when there were no wrong attempts', (tester) async {
    await start(tester);
    await tryPin(tester, '839201');
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(find.textContaining('wrong unlock'), findsNothing);
  });

  testWidgets('a delay counts down, blocks attempts, then lets go', (
    tester,
  ) async {
    await start(tester);
    repo.delay = const Duration(seconds: 65);
    await enter(tester, 'passphrase', '111111');
    await tester.tap(find.text('Unlock'));
    await tester.pump();
    await tester.pump();
    expect(
      find.text('Too many wrong attempts. Try again in 1:05.'),
      findsOneWidget,
    );
    final button = find.widgetWithText(FilledButton, 'Unlock');
    expect(tester.widget<FilledButton>(button).onPressed, isNull);

    await tester.pump(const Duration(seconds: 10));
    expect(find.textContaining('0:55'), findsOneWidget);

    repo.delay = Duration.zero;
    await tester.pump(const Duration(seconds: 55));
    await tester.pump();
    expect(find.textContaining('Too many'), findsNothing);
    await tryPin(tester, '839201');
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
  });

  testWidgets('a delay from before a restart shows on open', (tester) async {
    repo.delay = const Duration(minutes: 5);
    await start(tester);
    expect(find.textContaining('Try again in 5:00'), findsOneWidget);
    // Recovery is still possible meanwhile.
    await tapText(tester, 'Forgot your PIN or passphrase?');
    expect(find.text('Use your recovery phrase'), findsOneWidget);
  });

  testWidgets('number pad toggle', (tester) async {
    await start(tester);
    TextInputType keyboard() => tester
        .widget<SecretTextField>(find.byKey(const Key('passphrase')))
        .keyboardType;
    expect(keyboard(), TextInputType.visiblePassword);
    await tester.tap(find.byTooltip('Use number pad'));
    await tester.pump();
    expect(keyboard(), TextInputType.number);
  });

  testWidgets('biometrics prompt first, PIN is the fallback', (tester) async {
    biometrics
      ..enabled = true
      ..nextResult = BiometricResult.cancelled;
    await start(tester);
    expect(biometrics.calls, ['unlock']);
    await tryPin(tester, '839201');
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  group('forgot PIN', () {
    Future<void> submit(WidgetTester tester, String words) async {
      await enter(tester, 'recovery', words);
      await tapText(tester, 'Unlock');
    }

    testWidgets('recovery phrase leads to a new PIN', (tester) async {
      await start(tester);
      await tapText(tester, 'Forgot your PIN or passphrase?');
      await submit(tester, '  ${repo.recoveryWords.replaceAll(' ', '\n')} ');
      expect(find.text('Choose a new PIN or passphrase'), findsOneWidget);

      repo.failWrites = true;
      await enter(tester, 'passphrase', '471082');
      await enter(tester, 'confirm', '471082');
      await tapText(tester, 'Save');
      expect(find.textContaining("Couldn't read or write"), findsOneWidget);
      expect(container.read(setupProvider), isA<SetupNewSecret>());

      repo.failWrites = false;
      await enter(tester, 'passphrase', '471082');
      await enter(tester, 'confirm', '471082');
      await tapText(tester, 'Save');
      expect(repo.passphrase, '471082');
      expect(find.text('Photos & videos'), findsOneWidget);
    });

    testWidgets('needs 24 words; wrong ones stay locked', (tester) async {
      await start(tester);
      await tapText(tester, 'Forgot your PIN or passphrase?');
      await enter(tester, 'recovery', 'word1 word2');
      expect(find.text('2 of 24 words'), findsOneWidget);
      final button = find.widgetWithText(FilledButton, 'Unlock');
      expect(tester.widget<FilledButton>(button).onPressed, isNull);

      await submit(tester, FakeVaultRepository.fakeWords('other'));
      expect(find.textContaining("doesn't open a vault"), findsOneWidget);
      expect(
        container.read(vaultControllerProvider),
        isA<VaultLocked>().having(
          (s) => s.error,
          'error',
          VaultError.wrongSecretOrCorrupted,
        ),
      );
    });

    testWidgets('locking before choosing a new PIN keeps the old one', (
      tester,
    ) async {
      await start(tester);
      await tapText(tester, 'Forgot your PIN or passphrase?');
      await submit(tester, repo.recoveryWords);
      await tester.tap(find.byTooltip('Lock vault'));
      await tester.pumpAndSettle();
      expect(find.text('Vault locked'), findsOneWidget);
      expect(repo.passphrase, '839201');
    });
  });
}
