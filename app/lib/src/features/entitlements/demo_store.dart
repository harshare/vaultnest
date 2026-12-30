import 'package:vault/src/features/entitlements/pro_store.dart';

/// A made-up store that takes no money. For tests, and for debug builds that
/// ask for it (see `proStoreProvider`). It forgets everything on a restart.
class DemoStore extends ProStore {
  DemoStore();

  /// Pro was bought for good, and the app knows it.
  DemoStore.pro()
      : has = Owned.lifetime,
        saved = ProRecord(
          owned: Owned.lifetime,
          confirmedAt: DateTime.now(),
        );

  /// What the user has bought.
  Owned has = Owned.nothing;

  /// Whether a payment is on its way.
  bool pending = false;

  /// Whether purchases can be confirmed to the store.
  bool confirms = true;

  /// Whether the store can be reached.
  bool reachable = true;

  /// How long the store takes to say what the user has.
  Duration? delay;

  /// How the next purchase ends.
  BuyResult result = BuyResult.bought;

  /// What the app remembers.
  ProRecord? saved;

  /// How often the store was asked what the user has.
  int asked = 0;
  int managed = 0;

  /// Runs while the store's own screen would be showing.
  Future<void> Function()? whileBuying;

  void Function()? _onChanged;

  /// A payment arrived, or was taken back, outside the app.
  void change(Owned owned) {
    has = owned;
    pending = false;
    _onChanged?.call();
  }

  @override
  void listen(void Function() onChanged) => _onChanged = onChanged;

  @override
  Future<ProRecord?> load() async => saved;

  @override
  Future<void> save(ProRecord record) async => saved = record;

  @override
  Future<StoreAnswer> owned() async {
    asked++;
    if (delay case final delay?) await Future<void>.delayed(delay);
    if (!reachable) throw const StoreUnavailable();
    return (owned: has, pending: pending, settled: !pending && confirms);
  }

  @override
  Future<List<ProOffer>> offers(Set<ProPlan> plans) async {
    if (!reachable) throw const StoreUnavailable();
    return [
      for (final offer in const [
        ProOffer(ProPlan.monthly, price: r'$2.99'),
        ProOffer(ProPlan.yearly, price: r'$19.99', trial: '7 days'),
        ProOffer(ProPlan.lifetime, price: r'$39.99'),
      ])
        if (plans.contains(offer.plan)) offer,
    ];
  }

  @override
  Future<BuyResult> buy(ProPlan plan) async {
    await whileBuying?.call();
    switch (result) {
      case BuyResult.bought:
        has = plan == ProPlan.lifetime ? Owned.lifetime : Owned.subscription;
      case BuyResult.pending:
        pending = true;
      case BuyResult.cancelled || BuyResult.failed:
    }
    return result;
  }

  @override
  Future<bool> manage() async {
    managed++;
    return true;
  }
}
