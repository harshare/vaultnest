import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:vault/src/features/camera/camera_screen.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/free_usage.dart';
import 'package:vault/src/features/entitlements/paywall.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/safe_copy/safe_copy_screen.dart';
import 'package:vault/src/rust/api/documents.dart';
import 'package:vault/src/rust/api/expiry.dart';

import '../../fake_biometrics.dart';
import '../../fake_disguise.dart';
import '../../fake_reminders.dart';
import '../../fake_vault_repository.dart';
import '../../pump_vault_app.dart';

const _tomorrow = 1798070400; // 2026-12-24, in UTC

void main() {
  late FakeVaultRepository repo;
  late DemoStore store;
  late FakeReminderService reminders;
  late FakeDisguise disguise;
  late ProviderContainer container;

  setUp(() {
    repo = FakeVaultRepository(passphrase: '839201');
    store = DemoStore();
    reminders = FakeReminderService();
    disguise = FakeDisguise();
  });

  Future<void> start(
    WidgetTester tester, {
    bool disguised = false,
    Set<ProPlan>? plans,
  }) async {
    tester.view.physicalSize = const Size(1200, 5400);
    addTearDown(tester.view.reset);
    container = await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics()..repository = repo,
      store: store,
      plans: plans,
      reminders: reminders,
      disguise: disguise,
      disguised: disguised,
      clock: () => DateTime(2026, 12, 23, 12),
    );
  }

  Future<void> unlock(WidgetTester tester, [String pin = '839201']) async {
    if (find.byType(TextField).evaluate().isEmpty) {
      await tester.longPress(find.byKey(const Key('key =')));
      await tester.pumpAndSettle();
    }
    await enter(tester, 'passphrase', pin);
    await tapText(tester, 'Unlock');
  }

  Future<void> back(WidgetTester tester) async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
  }

  Finder paywall(String title) => find.descendant(
        of: find.byType(PaywallScreen),
        matching: find.text(title),
      );

  testWidgets('it is not shown at launch, and has what is needed to decide', (
    tester,
  ) async {
    await start(tester);
    await unlock(tester);
    expect(find.byType(PaywallScreen), findsNothing);

    await tapInMenu(
      tester,
      'Get Pro',
    );
    expect(paywall('Keep everything in your vault'), findsOneWidget);
    for (final text in [
      'Backup, restore and export are always free.',
      'Pay once. No subscription.',
      '0 of 75 photos, videos and files used',
      '0 of 2 documents used',
      'One payment, yours to keep',
      r'Unlock Pro for $39.99',
      'Restore purchases',
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    final nothingElse = RegExp(
      'month|year|trial|7 days|cancel',
      caseSensitive: false,
    );
    expect(find.textContaining(nothingElse), findsNothing);
    await tapText(tester, r'Unlock Pro for $39.99');
    // It was opened by hand, so it stays and says so.
    expect(find.text('You have Pro'), findsOneWidget);
    expect(find.text('Manage in Google Play'), findsNothing);
    expect(container.read(proProvider).owned, Owned.lifetime);
  });

  testWidgets('after a reinstall, the home screen shows no Pro label', (
    tester,
  ) async {
    store.has = Owned.lifetime;
    await start(tester);
    await unlock(tester);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Pro'), findsNothing);
    await tapText(tester, 'Camera');
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('what the Pro page finds reaches the home screen, for good', (
    tester,
  ) async {
    store
      ..has = Owned.lifetime
      ..reachable = false;
    await start(tester);
    await unlock(tester);
    expect(find.text('Pro'), findsOneWidget);
    store.reachable = true;
    await tapInMenu(
      tester,
      'Get Pro',
    );
    expect(find.text('You have Pro'), findsOneWidget);
    await back(tester);
    await back(tester);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Pro'), findsNothing);
    // It was saved, not just shown.
    expect(store.saved!.owned, Owned.lifetime);
  });

  testWidgets('a slow answer reaches the open home screen by itself', (
    tester,
  ) async {
    store
      ..has = Owned.lifetime
      ..delay = const Duration(seconds: 5);
    await start(tester);
    await unlock(tester);
    expect(find.text('Pro'), findsOneWidget);
    expect(find.textContaining('Get Pro'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Pro'), findsNothing);
    expect(find.textContaining('Get Pro'), findsNothing);
  });

  testWidgets('a slow answer reaches the open menu by itself', (
    tester,
  ) async {
    store
      ..has = Owned.lifetime
      ..delay = const Duration(seconds: 5);
    await start(tester);
    await unlock(tester);
    await tester.tap(find.byTooltip('Menu'));
    await tester.pumpAndSettle();
    expect(find.text('On. No limits, and every feature'), findsNothing);
    expect(find.text('Get Pro'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('On. No limits, and every feature'), findsOneWidget);
    expect(find.textContaining('Get Pro'), findsNothing);
    await back(tester);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Pro'), findsNothing);
  });

  testWidgets('a slow answer clears the usage line above an open list', (
    tester,
  ) async {
    store
      ..has = Owned.lifetime
      ..delay = const Duration(seconds: 5);
    await start(tester);
    await unlock(tester);
    await tapText(tester, 'Photos & videos');
    expect(find.text('Get Pro'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.byType(FreeUsageBar), findsOneWidget);
    expect(find.text('Get Pro'), findsNothing);
    expect(find.textContaining('of 75'), findsNothing);
  });

  testWidgets('a slow answer on the Pro page reaches the home screen', (
    tester,
  ) async {
    store
      ..has = Owned.lifetime
      ..reachable = false;
    await start(tester);
    await unlock(tester);
    store
      ..reachable = true
      ..delay = const Duration(seconds: 5);
    await tapInMenu(
      tester,
      'Get Pro',
    );
    expect(find.text('You have Pro'), findsNothing);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    expect(find.text('You have Pro'), findsOneWidget);
    await back(tester);
    await back(tester);
    expect(find.text('Camera'), findsOneWidget);
    expect(find.text('Pro'), findsNothing);
  });

  testWidgets(
      'it leaves out the disguise where there is none, and fits a '
      'small screen with large text', (tester) async {
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = const Size(320, 640);
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.view.reset);
    addTearDown(tester.platformDispatcher.clearAllTestValues);
    await pumpVaultApp(
      tester,
      repo,
      FakeBiometrics()..repository = repo,
      store: store,
    );
    await unlock(tester);
    await tapInMenu(tester, 'Get Pro');
    await tester.scrollUntilVisible(
      find.text('Restore purchases'),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('Decoy vault', skipOffstage: false), findsOneWidget);
    expect(
      find.textContaining(
        RegExp('calculator|disguise', caseSensitive: false),
        skipOffstage: false,
      ),
      findsNothing,
    );
  });

  testWidgets('subscriptions are ready for when they are sold', (
    tester,
  ) async {
    await start(tester, plans: ProPlan.values.toSet());
    await unlock(tester);
    await tapText(tester, 'Camera');
    for (final text in [
      r'$2.99 a month',
      r'$19.99 a year',
      'First 7 days free',
      r'$39.99 once',
      'Start free trial',
    ]) {
      expect(find.text(text), findsOneWidget, reason: text);
    }
    expect(
      find.textContaining(r'Free for 7 days, then $19.99 every year until'),
      findsOneWidget,
    );
    await tapText(tester, r'$2.99 a month');
    expect(find.text('Subscribe'), findsOneWidget);
    expect(find.textContaining(r'$2.99 every month until'), findsOneWidget);
    await tapText(tester, r'$39.99 once');
    expect(find.textContaining('until you cancel'), findsNothing);
    expect(find.textContaining('If a subscription ends'), findsOneWidget);
    await tapText(tester, r'$19.99 a year');
    await tapText(tester, 'Start free trial');
    expect(find.byType(CameraScreen), findsOneWidget);
    expect(container.read(proProvider).owned, Owned.subscription);
  });

  testWidgets('after buying, the camera opens as the user wanted', (
    tester,
  ) async {
    await start(tester);
    await unlock(tester);
    await tapText(tester, 'Camera');
    expect(paywall('The camera is part of Pro'), findsOneWidget);
    expect(find.byType(CameraScreen), findsNothing);
    await tester.tap(find.text(r'Unlock Pro for $39.99'));
    await tester.pumpAndSettle();
    expect(find.byType(PaywallScreen), findsNothing);
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('a purchase from before is found when the paywall opens', (
    tester,
  ) async {
    await start(tester);
    await unlock(tester);
    store.has = Owned.subscription;
    await tapText(tester, 'Camera');
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('without the store it says so, and can be tried again', (
    tester,
  ) async {
    store.reachable = false;
    await start(tester);
    await unlock(tester);
    await tapText(tester, 'Camera');
    expect(find.textContaining("Google Play can't be reached"), findsOneWidget);
    await tapText(tester, 'Restore purchases');
    expect(
      find.text("Google Play can't be reached right now."),
      findsOneWidget,
    );
    store.reachable = true;
    await tapText(tester, 'Try again');
    expect(find.text(r'Unlock Pro for $39.99'), findsOneWidget);
    await tapText(tester, 'Restore purchases');
    expect(find.textContaining('There is no Pro purchase'), findsOneWidget);
    store.has = Owned.lifetime;
    await tapText(tester, 'Restore purchases');
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('cancelled, failed and pending purchases', (tester) async {
    await start(tester);
    await unlock(tester);
    await tapText(tester, 'Camera');
    store.result = BuyResult.cancelled;
    await tapText(tester, r'Unlock Pro for $39.99');
    expect(find.byType(SnackBar), findsNothing);
    store.result = BuyResult.failed;
    await tapText(tester, r'Unlock Pro for $39.99');
    expect(find.textContaining("That didn't work"), findsOneWidget);
    store.result = BuyResult.pending;
    await tapText(tester, r'Unlock Pro for $39.99');
    expect(find.textContaining('waiting for your payment'), findsOneWidget);
    expect(find.text(r'Unlock Pro for $39.99'), findsNothing);
    store.change(Owned.subscription);
    await tester.pumpAndSettle();
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('a lock during the purchase loses nothing', (tester) async {
    await start(tester);
    await unlock(tester);
    await tapText(tester, 'Camera');
    store.whileBuying = repo.lock;
    await tester.tap(find.text(r'Unlock Pro for $39.99'));
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    expect(find.text('Vault locked'), findsOneWidget);
    await unlock(tester);
    await tapText(tester, 'Camera');
    expect(find.byType(CameraScreen), findsOneWidget);
  });

  testWidgets('what needs Pro asks for it before anything starts', (
    tester,
  ) async {
    repo
      ..unlockNatively()
      ..addDocument(
        'scan',
        details: const DocumentDetails(
          docType: 'passport',
          expiryDate: _tomorrow,
        ),
      );
    await start(tester);
    await unlock(tester);

    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Set up a decoy vault');
    expect(paywall('The decoy vault is part of Pro'), findsOneWidget);
    await back(tester);
    await back(tester);

    await tapText(tester, 'Calculator disguise');
    await tapText(tester, 'Turn on');
    expect(
      paywall('The calculator disguise is part of Pro'),
      findsOneWidget,
    );
    expect(disguise.switches, isEmpty);
    await back(tester);
    await back(tester);
    await back(tester);

    await tapText(tester, 'Documents');
    // Seeing what expires is free, being reminded isn't.
    expect(find.text('Expires tomorrow'), findsOneWidget);
    await tester.tap(find.byTooltip('Reminders'));
    await tester.pumpAndSettle();
    expect(find.byType(ProBadge), findsNWidgets(2));
    await tapText(tester, 'Remind me before documents expire');
    expect(paywall('Reminders are part of Pro'), findsOneWidget);
    await back(tester);
    await tapText(tester, 'Number');
    expect(paywall('Reminders are part of Pro'), findsOneWidget);
    await back(tester);
    expect(reminders.requests, 0);
    final settings = await repo.expirySettings();
    expect((settings.remind, settings.widget), (false, ExpiryWidget.off));
    await back(tester);

    await tester.tap(find.text('scan').last);
    await tester.pumpAndSettle();
    expect(find.byType(ProBadge), findsOneWidget);
    await tapText(tester, 'Share a safe copy');
    expect(paywall('Safe copies are part of Pro'), findsOneWidget);
    expect(find.byType(SafeCopyScreen), findsNothing);
  });

  testWidgets('searching the text needs Pro, searching names does not', (
    tester,
  ) async {
    repo
      ..unlockNatively()
      ..textOnPages = 'Republic of Utopia'
      ..addDocument('My passport')
      ..addDocument('Car insurance');
    await start(tester);
    await unlock(tester);
    await tapText(tester, 'Documents');
    Future<void> search(String text) =>
        enter(tester, 'document-search', text).then(
          (_) => tester.pumpAndSettle(),
        );
    await search('PASS my');
    expect(find.text('My passport'), findsOneWidget);
    expect(find.text('Car insurance'), findsNothing);
    await search('utopia');
    expect(find.text('Nothing found'), findsOneWidget);
    await tapText(tester, 'Search the text on the pages too');
    expect(paywall('Searching the text is part of Pro'), findsOneWidget);
    await tapText(tester, r'Unlock Pro for $39.99');
    // The search that was open goes on with the text.
    expect(find.text('Nothing found'), findsNothing);
    expect(find.text('My passport'), findsOneWidget);
    expect(find.text('Search the text on the pages too'), findsNothing);
  });

  testWidgets('when Pro ends, what is on stays on and can be turned off', (
    tester,
  ) async {
    repo
      ..unlockNatively()
      ..addDocument(
        'scan',
        details: const DocumentDetails(docType: '', expiryDate: _tomorrow),
      )
      ..decoyPassphrase = '471082';
    reminders.allowed = true;
    await start(tester, disguised: true);

    // The decoy opens. In it, reminders were turned on.
    await unlock(tester, '471082');
    expect(container.read(entitlementsProvider).isPro, isFalse);
    repo.addDocument(
      'card',
      details: const DocumentDetails(docType: '', expiryDate: _tomorrow),
    );
    await repo.setExpirySettings(
      ExpirySettings(
        remind: true,
        daysBefore: (await repo.expirySettings()).daysBefore,
        widget: ExpiryWidget.count,
      ),
    );
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();
    await unlock(tester, '471082');
    expect(reminders.plan!.documents, hasLength(1));
    await tapText(tester, 'Documents');
    await tester.tap(find.byTooltip('Reminders'));
    await tester.pumpAndSettle();
    await tapText(tester, 'Remind me before documents expire');
    expect(find.byType(PaywallScreen), findsNothing);
    expect((await repo.expirySettings()).remind, isFalse);
    await tester.tap(find.byTooltip('Lock vault'));
    await tester.pumpAndSettle();

    // The vault can delete its decoy, and the calculator can go.
    await unlock(tester);
    await tapInMenu(tester, 'Decoy vault');
    await tapText(tester, 'Delete the decoy vault');
    await tapText(tester, 'Delete');
    expect(find.text('Set up a decoy vault'), findsOneWidget);
    await back(tester);
    await tapText(tester, 'Calculator disguise');
    await tapText(tester, 'Turn off');
    expect(disguise.switches, [false]);
  });

  testWidgets('a subscriber can manage it in the store', (tester) async {
    store
      ..has = Owned.subscription
      ..saved = ProRecord(
        owned: Owned.subscription,
        confirmedAt: DateTime(2026, 12, 23),
      );
    await start(tester);
    await unlock(tester);
    expect(find.text('Pro'), findsNothing, reason: 'no badges');
    expect(find.textContaining('Get Pro'), findsNothing);
    await tapInMenu(tester, 'Pro');
    expect(find.text('You have Pro'), findsOneWidget);
    await tapText(tester, 'Manage in Google Play');
    expect(store.managed, 1);
  });
}
