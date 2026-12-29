import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';
import 'package:vault/src/features/entitlements/pro_store.dart';

/// Google Play's billing on a real device. Until the products are set up in
/// the Play Console there is nothing to buy, but it has to answer, or say that
/// it can't, and not crash.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  testWidgets('the store answers or is unavailable, and Pro is remembered', (
    tester,
  ) async {
    final store = ProStore();
    final before = await store.load();
    final record = ProRecord(
      owned: Owned.subscription,
      confirmedAt: DateTime.fromMillisecondsSinceEpoch(1798000000000),
    );
    await store.save(record);
    final after = (await store.load())!;
    await store.save(
      before ?? ProRecord(owned: Owned.nothing, confirmedAt: DateTime.now()),
    );
    expect(
      (after.owned, after.confirmedAt, after.askAgain),
      (record.owned, record.confirmedAt, false),
    );

    // At the same time, as when the paywall opens.
    await Future.wait([
      for (final ask in [
        store.owned,
        () => store.offers({ProPlan.lifetime}),
        () => store.offers(ProPlan.values.toSet()),
      ])
        () async {
          try {
            await ask();
          } on StoreUnavailable {
            // No Play Store, or nobody is signed in.
          }
        }(),
    ]);
  });
}
