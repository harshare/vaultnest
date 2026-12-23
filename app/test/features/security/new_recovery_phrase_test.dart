import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/onboarding/setup.dart';

import '../../fake_biometrics.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  const tile = 'Get new recovery words';
  final fresh = FakeVaultRepository.fakeWords('fresh');
  late FakeVaultRepository repo;
  late ProviderContainer container;
  late String old;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    old = repo.recoveryWords;
  });

  Future<void> unlock(WidgetTester tester, String pin) async {
    await enter(tester, 'passphrase', pin);
    await tapText(tester, 'Unlock');
  }

  Future<void> toWords(WidgetTester tester, {String pin = '839201'}) async {
    await tapInMenu(tester, tile);
    await enter(tester, 'passphrase', pin);
    await tapText(tester, 'Show new words');
  }

  Future<void> start(WidgetTester tester) async {
    container = await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics()..repository = repo,
    );
    await unlock(tester, '839201');
  }

  Future<void> typeBack(WidgetTester tester) async {
    await tapText(tester, "I've written them down");
    await enter(tester, 'recovery', fresh);
    await tapText(tester, 'Continue');
  }

  testWidgets('PIN, new words, typed back, then the old ones are gone', (
    tester,
  ) async {
    await start(tester);
    await toWords(tester);
    expect(find.text('1. fresha'), findsOneWidget);
    expect(repo.recoveryWords, old, reason: 'not yet');

    await typeBack(tester);
    expect(repo.recoveryWords, fresh);
    expect(find.textContaining('so throw them away'), findsOneWidget);
    await tapText(tester, 'Done');
    // Straight home: no biometric or backup offer as in setup.
    expect(find.text('Photos & videos'), findsOneWidget);
  });

  testWidgets('a wrong PIN shows nothing', (tester) async {
    await start(tester);
    await toWords(tester, pin: '000000');
    expect(find.text('Wrong PIN, pattern or passphrase.'), findsOneWidget);
    expect(container.read(setupProvider), isNull);
    expect(repo.newRecoveryWords, isNull);
  });

  testWidgets('with backup on, it says to keep the old words for now', (
    tester,
  ) async {
    await start(tester);
    await repo.enableBackup(wifiOnly: true);
    await toWords(tester);
    await typeBack(tester);
    expect(find.textContaining('until the next backup'), findsOneWidget);
  });

  testWidgets('stopping keeps the old words, from either screen', (
    tester,
  ) async {
    await start(tester);
    for (final further in [false, true]) {
      await toWords(tester);
      if (further) await tapText(tester, "I've written them down");
      await tapText(tester, 'Stop and keep my old words');
      expect(find.text('Photos & videos'), findsOneWidget);
      expect(repo.newRecoveryWords, isNull);
      expect(repo.recoveryWords, old);
    }
  });

  testWidgets('locking halfway keeps the old words and asks nothing later', (
    tester,
  ) async {
    await start(tester);
    await toWords(tester);
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    expect(find.textContaining('fresha'), findsNothing);
    await unlock(tester, '839201');
    expect(find.text('Photos & videos'), findsOneWidget);
    expect(repo.recoveryWords, old);
  });

  testWidgets('a failed save keeps the old words, and can be tried again', (
    tester,
  ) async {
    await start(tester);
    await toWords(tester);
    repo.failWrites = true;
    await typeBack(tester);
    expect(find.text('Something went wrong. Try again.'), findsOneWidget);
    expect(repo.recoveryWords, old);
    repo.failWrites = false;
    await tapText(tester, 'Continue');
    expect(repo.recoveryWords, fresh);
  });
}
