import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';
import 'package:vault/src/features/entitlements/entitlements.dart';
import 'package:vault/src/features/entitlements/pro_controller.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';
import 'package:vault/src/features/reminders/reminders.dart';
import 'package:vault/src/vault/vault_providers.dart';

import '../../fake_vault_repository.dart';

void main() {
  late DemoStore store;
  late DateTime now;
  late ProviderContainer container;

  /// Starts the app anew, with what the store remembers.
  Future<ProController> start() async {
    container = ProviderContainer(
      overrides: [
        vaultRepositoryProvider.overrideWithValue(FakeVaultRepository()),
        proStoreProvider.overrideWithValue(store),
        clockProvider.overrideWithValue(() => now),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(proProvider.notifier);
    await controller.ready;
    return controller;
  }

  bool isPro() => container.read(entitlementsProvider).isPro;

  Future<void> unlock() async {
    final vault = container.read(vaultControllerProvider.notifier);
    await vault.lock();
    await vault.unlock('correct horse');
    await pumpEventQueue();
  }

  setUp(() {
    store = DemoStore();
    now = DateTime(2026, 12, 22, 12);
  });

  test(
      'without Pro there are limits, and the store is left alone after two '
      'answers', () async {
    await start();
    expect(store.asked, 0, reason: 'not before a vault is open');
    await unlock();
    final free = container.read(entitlementsProvider);
    expect((free.isPro, free.mediaLimit, free.documentLimit), (false, 75, 2));
    expect(store.asked, 1);
    await unlock();
    expect(store.asked, 2);
    now = now.add(const Duration(days: 400));
    await unlock();
    await start();
    await unlock();
    expect(store.asked, 2);
  });

  test('after a reinstall, Pro comes back when a vault is opened', () async {
    store.has = Owned.lifetime;
    await start();
    expect(isPro(), isFalse);
    await unlock();
    expect(isPro(), isTrue);
    await unlock();
    expect(store.asked, 1);
  });

  test('after a reinstall offline, every unlock asks until the store answers',
      () async {
    store
      ..has = Owned.lifetime
      ..reachable = false;
    await start();
    await unlock();
    await unlock();
    expect((isPro(), store.asked), (false, 2));
    expect(store.saved, isNull);
    await start();
    store.reachable = true;
    await unlock();
    expect(isPro(), isTrue);
  });

  test('a store that learns of the purchase late is asked again', () async {
    await start();
    await unlock();
    expect(isPro(), isFalse);
    store.has = Owned.lifetime;
    await unlock();
    expect(isPro(), isTrue);
  });

  test('buying Pro lifts the limits, also after a restart offline', () async {
    final controller = await start();
    expect(await controller.buy(ProPlan.yearly), BuyResult.bought);
    final pro = container.read(entitlementsProvider);
    expect((pro.isPro, pro.mediaLimit, pro.documentLimit), (true, null, null));
    store.reachable = false;
    await start();
    expect(isPro(), isTrue);
  });

  test('the app may go to the background while buying', () async {
    final controller = await start();
    final vault = container.read(vaultControllerProvider.notifier);
    bool? suspended;
    store.whileBuying = () async => suspended = vault.autoLockSuspended;
    await controller.buy(ProPlan.monthly);
    expect(suspended, isTrue);
    expect(vault.autoLockSuspended, isFalse);
  });

  test('Pro is checked once a day', () async {
    store.has = Owned.subscription;
    final controller = await start();
    await controller.refresh();
    expect(store.asked, 1);
    now = now.add(const Duration(hours: 23));
    await unlock();
    expect(store.asked, 1);
    now = now.add(const Duration(hours: 1));
    await unlock();
    expect(store.asked, 2);
    // The clock was set back: when that was is not known any more.
    now = now.subtract(const Duration(days: 400));
    await unlock();
    expect(store.asked, 3);
  });

  test('a subscription that ended turns Pro off', () async {
    store.has = Owned.subscription;
    final controller = await start();
    await controller.refresh();
    expect(isPro(), isTrue);
    store.has = Owned.nothing;
    now = now.add(const Duration(days: 1));
    await unlock();
    expect(isPro(), isFalse);
    expect(store.saved!.owned, Owned.nothing);
  });

  test('offline, a subscription goes on for 30 days', () async {
    store.has = Owned.subscription;
    await (await start()).refresh();
    store.reachable = false;
    now = now.add(const Duration(days: 30));
    await unlock();
    expect(isPro(), isTrue);
    now = now.add(const Duration(minutes: 1));
    await unlock();
    expect(isPro(), isFalse);
    expect(container.read(proProvider).owned, Owned.subscription);
    // The same after a restart, and back at once when the store answers.
    await start();
    expect(isPro(), isFalse);
    store.reachable = true;
    await unlock();
    expect(isPro(), isTrue);
  });

  test('what was bought once never runs out offline', () async {
    store.has = Owned.lifetime;
    await (await start()).refresh();
    store.reachable = false;
    now = now.add(const Duration(days: 4000));
    await start();
    await unlock();
    expect(isPro(), isTrue);
  });

  test('a payment that arrives later turns Pro on', () async {
    store.result = BuyResult.pending;
    final controller = await start();
    expect(await controller.buy(ProPlan.lifetime), BuyResult.pending);
    expect(isPro(), isFalse);
    expect(container.read(proProvider).isPending, isTrue);

    // While the app runs.
    store.change(Owned.lifetime);
    await pumpEventQueue();
    expect(isPro(), isTrue);
    expect(container.read(proProvider).isPending, isFalse);

    // While it doesn't: the next unlock asks, without waiting for a day.
    store
      ..has = Owned.nothing
      ..pending = true;
    await controller.refresh();
    expect(isPro(), isFalse);
    store
      ..has = Owned.lifetime
      ..pending = false;
    await start();
    await unlock();
    expect(isPro(), isTrue);
  });

  test('a purchase is found if the app was closed during it', () async {
    final controller = await start();
    // The store's screen never comes back to this app.
    store.whileBuying = () => Completer<void>().future;
    unawaited(controller.buy(ProPlan.lifetime));
    await pumpEventQueue();
    store
      ..has = Owned.lifetime
      ..whileBuying = null;
    await start();
    expect(isPro(), isFalse);
    await unlock();
    expect(isPro(), isTrue);
  });

  test('a purchase that was not confirmed to the store is tried again',
      () async {
    store.confirms = false;
    final controller = await start();
    await controller.buy(ProPlan.lifetime);
    expect(isPro(), isTrue);
    final asked = store.asked;
    await unlock();
    expect(store.asked, asked + 1);
    store.confirms = true;
    await unlock();
    await unlock();
    expect(store.asked, asked + 2);
  });

  test('a cancelled purchase changes nothing', () async {
    store.result = BuyResult.cancelled;
    final controller = await start();
    await controller.refresh();
    final before = store.saved;
    expect(await controller.buy(ProPlan.yearly), BuyResult.cancelled);
    expect(isPro(), isFalse);
    expect(store.saved, before);
  });

  group('the channel to Android', () {
    TestWidgetsFlutterBinding.ensureInitialized();
    const channel = MethodChannel('vaultberry/pro');
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

    tearDown(() => messenger.setMockMethodCallHandler(channel, null));

    test('without Android there is no store', () async {
      final store = ProStore();
      expect(await store.load(), isNull);
      await expectLater(store.owned(), throwsA(isA<StoreUnavailable>()));
      await expectLater(
        store.offers({ProPlan.lifetime}),
        throwsA(isA<StoreUnavailable>()),
      );
      expect(await store.buy(ProPlan.monthly), BuyResult.failed);
      expect(await store.manage(), isFalse);
    });

    test('sends no more than the product, and reads the answers', () async {
      Object? saved;
      final calls = <(String, Object?)>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add((call.method, call.arguments));
        if (call.method == 'save') saved = call.arguments;
        return switch (call.method) {
          'load' => saved,
          'owned' => {'owned': 'lifetime', 'pending': false, 'settled': true},
          'offers' => [
              {'plan': 'yearly', 'price': '19,99 €', 'trial': 'P1W'},
              {'plan': 'lifetime', 'price': '39,99 €', 'trial': null},
            ],
          'buy' => 'cancelled',
          _ => null,
        };
      });
      final store = ProStore();
      expect(
        await store.owned(),
        (owned: Owned.lifetime, pending: false, settled: true),
      );
      final offers = await store.offers({ProPlan.yearly, ProPlan.lifetime});
      expect(
        [for (final o in offers) (o.plan, o.price, o.trial)],
        [
          (ProPlan.yearly, '19,99 €', '7 days'),
          (ProPlan.lifetime, '39,99 €', null),
        ],
      );
      expect(await store.buy(ProPlan.yearly), BuyResult.cancelled);
      expect(
        [for (final (method, arguments) in calls) '$method $arguments'],
        ['owned null', 'offers [yearly, lifetime]', 'buy yearly'],
      );

      await store.save(
        ProRecord(owned: Owned.subscription, confirmedAt: now, askAgain: true),
      );
      final record = (await store.load())!;
      expect(
        (record.owned, record.confirmedAt, record.askAgain),
        (Owned.subscription, now, true),
      );
    });

    test('periods are written out', () {
      expect(periodText('P7D'), '7 days');
      expect(periodText('P2W'), '14 days');
      expect(periodText('P1M'), '1 month');
      expect(periodText('P1M3D'), isNull);
    });
  });
}
