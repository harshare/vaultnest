import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/security/biometric_unlock.dart';
import 'package:vault/src/features/security/pattern_pad.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  const tile = 'Change PIN, pattern or passphrase';
  const chooseNew = 'Choose a new PIN, pattern or passphrase';
  late FakeVaultRepository repo;
  late FakeBiometrics biometrics;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    biometrics = FakeBiometrics()..repository = repo;
  });

  Future<void> open(WidgetTester tester) async {
    container = await pumpVaultApp(tester, repo, biometrics);
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
    await tapInMenu(tester, tile);
  }

  Future<void> confirmCurrent(WidgetTester tester, String secret) async {
    await enter(tester, 'passphrase', secret);
    await tapText(tester, 'Continue');
  }

  testWidgets('PIN to pattern, then unlocks with the pattern', (tester) async {
    await open(tester);
    await confirmCurrent(tester, '839201');
    expect(find.text(chooseNew), findsOneWidget);
    await tapText(tester, 'Pattern');
    await drawPattern(tester, goodPattern);
    await drawPattern(tester, goodPattern);
    await tapText(tester, 'Save');
    expect(repo.passphrase, 'pattern5:bfgmlqr');
    expect(find.textContaining('Changed.'), findsOneWidget);
    expect(find.text(tile), findsOneWidget);

    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    await drawPattern(tester, goodPattern);
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('old 3x3 pattern to a 5x5 one', (tester) async {
    await open(tester);
    repo.passphrase = 'pattern:4016528';
    await tapText(tester, 'Use pattern');
    await tapText(tester, 'Use an older 3 x 3 pattern');
    await drawPattern(
      tester,
      [4, 0, 1, 6, 5, 2, 8],
      grid: PatternGrid.threeByThree,
    );
    await tapText(tester, 'Pattern');
    await drawPattern(tester, goodPattern);
    await drawPattern(tester, goodPattern);
    await tapText(tester, 'Save');
    expect(repo.passphrase, 'pattern5:bfgmlqr');

    // Unlocking opens on the grid of the new one.
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    await drawPattern(tester, goodPattern);
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('pattern to passphrase', (tester) async {
    await open(tester);
    repo.passphrase = 'pattern5:bfgmlqr';
    await tapText(tester, 'Use pattern');
    await drawPattern(tester, goodPattern);
    await tapText(tester, 'Passphrase');
    await enter(tester, 'passphrase', 'maple orbit candle fern');
    await enter(tester, 'confirm', 'maple orbit candle fern');
    await tapText(tester, 'Save');
    expect(repo.passphrase, 'maple orbit candle fern');
  });

  testWidgets('a wrong current PIN changes nothing and stays open', (
    tester,
  ) async {
    await open(tester);
    await confirmCurrent(tester, '111111');
    expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);
    expect(find.text(chooseNew), findsNothing);
    expect(repo.failures, 1);
    expect(repo.passphrase, '839201');
    expect(container.read(vaultControllerProvider), isA<VaultUnlocked>());
  });

  testWidgets('a delay blocks more tries', (tester) async {
    await open(tester);
    repo.delay = const Duration(seconds: 30);
    await enter(tester, 'passphrase', '839201');
    await tester.tap(find.text('Continue'));
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Try again in 0:30'), findsOneWidget);
    final button = find.widgetWithText(FilledButton, 'Continue');
    expect(tester.widget<FilledButton>(button).onPressed, isNull);
    // Let the countdown's timer end with the screen.
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('a failed save keeps the old PIN and can be retried', (
    tester,
  ) async {
    await open(tester);
    await confirmCurrent(tester, '839201');
    Future<void> save() async {
      await enter(tester, 'passphrase', '471082');
      await enter(tester, 'confirm', '471082');
      await tapText(tester, 'Save');
    }

    repo.failWrites = true;
    await save();
    expect(find.textContaining("Couldn't read or write"), findsOneWidget);
    expect(repo.passphrase, '839201');
    repo.failWrites = false;
    await save();
    expect(repo.passphrase, '471082');
  });

  testWidgets('leaving after the first step asks again', (tester) async {
    await open(tester);
    await confirmCurrent(tester, '839201');
    await tester.pageBack();
    await tester.pumpAndSettle();
    await tapText(tester, tile);
    expect(find.text(chooseNew), findsNothing);
    expect(find.text('Continue'), findsOneWidget);
    expect(repo.passphrase, '839201');
  });

  testWidgets('forgot it: locks and asks for the recovery phrase', (
    tester,
  ) async {
    await open(tester);
    await tapText(tester, 'Forgot it? Use your recovery phrase');
    expect(find.text('Use your recovery phrase'), findsOneWidget);
    expect(repo.isUnlocked, isFalse);
  });

  testWidgets('forgot it: no biometric prompt over the recovery screen', (
    tester,
  ) async {
    biometrics
      ..enabled = true
      ..nextResult = BiometricResult.cancelled;
    await open(tester);
    expect(biometrics.calls, ['unlock'], reason: 'prompt at launch');
    biometrics.calls.clear();

    await tapText(tester, 'Forgot it? Use your recovery phrase');
    expect(find.text('Use your recovery phrase'), findsOneWidget);
    expect(biometrics.calls, isEmpty);

    // Still offered on the unlock screen, one tap away.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(biometrics.calls, isEmpty);
    await tapText(tester, 'Unlock with biometrics');
    expect(biometrics.calls, ['unlock']);
  });
}
