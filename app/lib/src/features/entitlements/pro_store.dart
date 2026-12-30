import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:vault/src/features/entitlements/demo_store.dart';

/// The ways to buy Pro. `ProStore.kt` maps them to products in Google Play, and
/// `ProStore.swift` to those in the App Store.
enum ProPlan { monthly, yearly, lifetime }

/// The plans that are for sale, in the order of [ProPlan]. For now only the
/// one-time purchase: subscriptions come later. To bring them back, add them
/// here and set them up in the Play Console; everything else is still there,
/// and tested.
final proPlansProvider = Provider<Set<ProPlan>>(
  (ref) => const {ProPlan.lifetime},
);

/// What the user has bought.
enum Owned { nothing, subscription, lifetime }

/// A way to buy Pro, with what the store asks for it here.
@immutable
class ProOffer {
  const ProOffer(this.plan, {required this.price, this.trial});

  final ProPlan plan;

  /// Written by the store, with the currency.
  final String price;

  /// How long it is free at first, such as "7 days". Null if it isn't, also
  /// because this user had it before.
  final String? trial;
}

/// The store's answer to what the user has. `settled` is false if the store
/// has to be asked again soon: a payment is still on its way (`pending`), or
/// the purchase couldn't be confirmed to it.
typedef StoreAnswer = ({Owned owned, bool pending, bool settled});

/// What is remembered of the last [StoreAnswer], for when the store can't be
/// reached.
@immutable
class ProRecord {
  const ProRecord({
    required this.owned,
    required this.confirmedAt,
    this.askAgain = false,
  });

  final Owned owned;
  final DateTime confirmedAt;

  /// Whether to ask the store at the next unlock, however recent this is.
  final bool askAgain;
}

enum BuyResult { bought, pending, cancelled, failed }

/// The store can't be reached, or this phone has none.
class StoreUnavailable implements Exception {
  const StoreUnavailable();
}

/// Google Play's own billing (`ProStore.kt`), or the App Store's
/// (`ProStore.swift`). The app gives it nothing but
/// the product to buy.
class ProStore {
  static const _channel = MethodChannel('vaultberry/pro');

  /// Calls [onChanged] when a purchase changes outside of [buy], such as a
  /// payment that arrives later.
  void listen(void Function() onChanged) =>
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'changed') onChanged();
      });

  /// Null before the first [save].
  Future<ProRecord?> load() async {
    try {
      final saved = await _channel.invokeMapMethod<String, Object?>('load');
      if (saved == null) return null;
      return ProRecord(
        owned: Owned.values.asNameMap()[saved['owned']] ?? Owned.nothing,
        confirmedAt: DateTime.fromMillisecondsSinceEpoch(
          saved['confirmedAt']! as int,
        ),
        askAgain: saved['askAgain']! as bool,
      );
    } on MissingPluginException {
      return null; // tests
    } on PlatformException {
      return null;
    }
  }

  Future<void> save(ProRecord record) async {
    try {
      await _channel.invokeMethod<void>('save', {
        'owned': record.owned.name,
        'confirmedAt': record.confirmedAt.millisecondsSinceEpoch,
        'askAgain': record.askAgain,
      });
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// What the user has. Throws [StoreUnavailable].
  Future<StoreAnswer> owned() async {
    final answer = await _ask(
      () => _channel.invokeMapMethod<String, Object?>('owned'),
    );
    return (
      owned: Owned.values.byName(answer['owned']! as String),
      pending: answer['pending']! as bool,
      settled: answer['settled']! as bool,
    );
  }

  /// Fetches purchases that this phone doesn't know of yet, when the user asks
  /// to restore them. The App Store may want them to sign in. Google Play has
  /// no such step.
  Future<void> sync() async {
    try {
      await _channel.invokeMethod<void>('sync');
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  /// What can be bought of [plans]. Throws [StoreUnavailable].
  Future<List<ProOffer>> offers(Set<ProPlan> plans) async {
    final offers = await _ask(
      () => _channel.invokeListMethod<Map<Object?, Object?>>(
        'offers',
        [for (final plan in plans) plan.name],
      ),
    );
    return [
      for (final offer in offers)
        ProOffer(
          ProPlan.values.byName(offer['plan']! as String),
          price: offer['price']! as String,
          trial: switch (offer['trial']) {
            final String period => periodText(period),
            _ => null,
          },
        ),
    ];
  }

  /// Opens the store's own screen, on top of the app. Call [offers] first.
  Future<BuyResult> buy(ProPlan plan) async {
    try {
      final result = await _channel.invokeMethod<String>('buy', plan.name);
      return BuyResult.values.asNameMap()[result] ?? BuyResult.failed;
    } on MissingPluginException {
      return BuyResult.failed;
    } on PlatformException {
      return BuyResult.failed;
    }
  }

  /// Opens the user's subscriptions in the store. Returns false if it can't.
  Future<bool> manage() async {
    try {
      return await _channel.invokeMethod<bool>('manage') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  static Future<T> _ask<T>(Future<T?> Function() call) async {
    try {
      return await call() ?? (throw const StoreUnavailable());
    } on MissingPluginException {
      throw const StoreUnavailable();
    } on PlatformException {
      throw const StoreUnavailable();
    }
  }
}

/// "7 days" for the ISO 8601 period "P1W". Null if it isn't a simple one.
@visibleForTesting
String? periodText(String period) {
  final match = RegExp(r'^P(\d+)([DWMY])$').firstMatch(period);
  if (match == null) return null;
  final number = int.parse(match[1]!);
  final (count, unit) = switch (match[2]) {
    'D' => (number, 'day'),
    'W' => (number * 7, 'day'),
    'M' => (number, 'month'),
    _ => (number, 'year'),
  };
  return count == 1 ? '1 $unit' : '$count ${unit}s';
}

/// Tests override it with a [DemoStore]. A debug build started with
/// `--dart-define=DEMO_STORE=true` has one too, to try the paywall without
/// products in Google Play. Release builds can't.
final proStoreProvider = Provider<ProStore>(
  (ref) => kDebugMode && const bool.fromEnvironment('DEMO_STORE')
      ? DemoStore()
      : ProStore(),
);
