import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/disguise/calculator_screen.dart';
import 'package:vault/src/features/home/home_screen.dart';
import 'package:vault/src/vault/vault_providers.dart';
import 'package:vault/src/vault/vault_state.dart';

import '../../fake_biometrics.dart';
import '../../fake_disguise.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

void main() {
  late FakeVaultRepository repo;
  late FakeBiometrics biometrics;
  late FakeDisguise disguise;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    biometrics = FakeBiometrics()..repository = repo;
    disguise = FakeDisguise();
  });

  Future<void> start(WidgetTester tester, {bool? disguised = true}) async {
    container = await pumpVaultApp(
      tester,
      repo,
      biometrics,
      disguise: disguise,
      disguised: disguised,
    );
  }

  Future<void> press(WidgetTester tester, String keys) async {
    for (final key in keys.split('')) {
      await tester.tap(find.byKey(Key('key $key')));
      await tester.pump();
    }
    await tester.pumpAndSettle();
  }

  String display(WidgetTester tester) => tester
      .widget<Text>(
        find.descendant(
          of: find.byKey(const Key('display')),
          matching: find.byType(Text),
        ),
      )
      .data!;

  Future<void> holdEquals(WidgetTester tester) async {
    await tester.longPress(find.byKey(const Key('key =')));
    await tester.pumpAndSettle();
  }

  Future<void> toBackground(WidgetTester tester) async {
    [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ].forEach(tester.binding.handleAppLifecycleStateChanged);
    await tester.pumpAndSettle();
  }

  testWidgets('is a calculator that gives nothing away', (tester) async {
    biometrics.enabled = true;
    await start(tester);
    expect(find.byType(CalculatorScreen), findsOneWidget);
    expect(
      find.textContaining(RegExp('vault|unlock', caseSensitive: false)),
      findsNothing,
    );
    expect(biometrics.calls, isEmpty, reason: 'no prompt over it');
    final app = tester.widget<MaterialApp>(find.byType(MaterialApp));
    expect(app.title, 'Calculator');

    await press(tester, '12×3+4=');
    expect(display(tester), '40');
    await press(tester, '12345=');
    expect(display(tester), '12345');
    expect(repo.failures, 0, reason: 'too short for a PIN');
  });

  testWidgets('the PIN and = opens the vault, and locking hides it again', (
    tester,
  ) async {
    await start(tester);
    await press(tester, '839201=');
    expect(find.text('Photos & videos'), findsOneWidget);
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    expect(find.byType(CalculatorScreen), findsOneWidget);
    expect(display(tester), '0', reason: 'not the PIN');
  });

  testWidgets('coming back shows only the calculator, from the first frame', (
    tester,
  ) async {
    await start(tester);
    await press(tester, '839201=');
    expect(find.byType(HomeScreen), findsOneWidget);
    for (final state in [
      AppLifecycleState.inactive,
      AppLifecycleState.hidden,
      AppLifecycleState.paused,
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      tester.binding.handleAppLifecycleStateChanged(state);
      await tester.pump();
    }
    expect(find.byType(CalculatorScreen), findsOneWidget);
    expect(find.byType(HomeScreen, skipOffstage: false), findsNothing);
  });

  testWidgets("the decoy's PIN opens the decoy", (tester) async {
    repo.decoyPassphrase = '471082';
    await start(tester);
    await press(tester, '471082=');
    expect(repo.currentVaultId, 'decoy');
  });

  testWidgets('a wrong PIN looks like any number, but counts', (tester) async {
    await start(tester);
    repo.unlockGate = Completer();
    await press(tester, '111111=');
    expect(display(tester), '111111', reason: 'at once');
    repo.unlockGate!.complete();
    await tester.pumpAndSettle();
    expect(display(tester), '111111');
    expect(find.byType(CalculatorScreen), findsOneWidget);
    expect(find.textContaining('Wrong'), findsNothing);
    expect(repo.failures, 1);

    // A sum isn't an attempt, whatever it comes to.
    await press(tester, '839200+1=');
    expect(display(tester), '839201');
    expect(repo.failures, 1);
    expect(repo.isUnlocked, isFalse);
  });

  testWidgets('during the wait after wrong PINs the right one is a number', (
    tester,
  ) async {
    repo.delay = const Duration(seconds: 30);
    await start(tester);
    await press(tester, '839201=');
    expect(display(tester), '839201');
    await holdEquals(tester);
    expect(find.textContaining('Try again in 0:30'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('holding = shows the unlock screen until the app is left', (
    tester,
  ) async {
    await start(tester);
    await holdEquals(tester);
    expect(find.text('Vault locked'), findsOneWidget);
    await enter(tester, 'passphrase', 'wrong');
    await tapText(tester, 'Unlock');
    expect(find.text('Vault locked'), findsOneWidget);

    await toBackground(tester);
    expect(find.byType(CalculatorScreen), findsOneWidget);

    await holdEquals(tester);
    await tapText(tester, 'Forgot your PIN, pattern or passphrase?');
    expect(find.byKey(const Key('recovery')), findsOneWidget);
  });

  testWidgets('"Forgot it?" gets past the calculator', (tester) async {
    await start(tester);
    await press(tester, '839201=');
    await tapInMenu(tester, 'Change PIN, pattern or passphrase');
    await tapText(tester, 'Forgot it? Use your recovery phrase');
    expect(find.byKey(const Key('recovery')), findsOneWidget);
  });

  testWidgets('without a vault, holding = starts the setup', (tester) async {
    repo.hasVault = false;
    await start(tester);
    await press(tester, '839201=');
    expect(repo.failures, 0);
    await holdEquals(tester);
    expect(find.text('Next'), findsOneWidget);
  });

  testWidgets('turning it on locks first', (tester) async {
    await start(tester, disguised: false);
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
    await tapInMenu(tester, 'Calculator disguise');
    bool? open;
    disguise.onSet = () => open = repo.isUnlocked;
    await tapText(tester, 'Turn on');
    expect(disguise.switches, [true]);
    expect(open, isFalse);
    expect(container.read(vaultControllerProvider), isA<VaultLocked>());
  });

  testWidgets('says so if the icon could not be changed', (tester) async {
    disguise.works = false;
    await start(tester);
    await press(tester, '839201=');
    await tapInMenu(tester, 'Calculator disguise');
    await tapText(tester, 'Turn off');
    expect(disguise.switches, [false]);
    expect(find.text("The icon couldn't be changed."), findsOneWidget);
  });

  testWidgets('is not offered where the icon is fixed', (tester) async {
    await start(tester, disguised: null);
    await enter(tester, 'passphrase', '839201');
    await tapText(tester, 'Unlock');
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.text('Decoy vault'), findsOneWidget);
    expect(find.text('Calculator disguise'), findsNothing);
  });
}
