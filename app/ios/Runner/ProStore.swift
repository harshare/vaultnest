import Flutter
import StoreKit
import UIKit

/// Buys Pro through the App Store, for
/// `lib/src/features/entitlements/pro_store.dart`. What `ProStore.kt` is on
/// Android.
///
/// StoreKit talks to Apple, in a process of iOS; this app opens no connection.
/// Nothing is passed on but the product to buy, not even an account id
/// (`appAccountToken`). It isn't asked anything before Dart does, so not before
/// Pro comes up.
@MainActor
final class ProStore {
  private let channel: FlutterMethodChannel
  private let purchases = ProPurchases()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vaultberry/pro", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      Task { @MainActor in await self?.handle(call, result) }
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) async {
    if ["owned", "offers", "buy", "sync"].contains(call.method) {
      purchases.listen { [weak self] in self?.channel.invokeMethod("changed", arguments: nil) }
    }
    switch call.method {
    case "load": result(purchases.load())
    case "save":
      purchases.save(call.arguments as? [String: Any] ?? [:])
      result(nil)
    case "owned": result(await purchases.owned())
    case "offers":
      do {
        result(try await purchases.offers(call.arguments as? [String] ?? []))
      } catch {
        result(FlutterError(code: "unavailable", message: nil, details: nil))
      }
    case "buy": result(await purchases.buy(call.arguments as? String ?? "").rawValue)
    case "sync":
      // Failed or cancelled: what is known here is asked for next, all the same.
      try? await AppStore.sync()
      result(nil)
    case "manage": result(await manage())
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func manage() async -> Bool {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    guard let scene = scenes.first else { return false }
    return (try? await AppStore.showManageSubscriptions(in: scene)) != nil
  }
}

/// What the user has bought, and buying it. Apart from the channel, so that
/// `ProPurchasesTests.swift` can run it against Apple's test store.
@MainActor
final class ProPurchases {
  /// The products, as they have to be set up in App Store Connect. The
  /// subscriptions are only needed once `proPlansProvider` in Dart sells them.
  /// The keys are the names of `ProPlan` in Dart, in their order on the paywall.
  nonisolated static let products: KeyValuePairs = [
    "monthly": "uk.co.emergys.vaultberry.pro_monthly",
    "yearly": "uk.co.emergys.vaultberry.pro_yearly",
    "lifetime": lifetime,
  ]
  nonisolated static let lifetime = "uk.co.emergys.vaultberry.pro_lifetime"

  /// The names of `BuyResult` in Dart.
  enum BuyResult: String { case bought, pending, cancelled, failed }

  /// Someone else, such as a parent, has this long to approve a purchase.
  private static let approvalTime: TimeInterval = 24 * 60 * 60

  /// Whether the user has Pro, and when the store said so. Nothing of a vault.
  private let defaults: UserDefaults
  private let now: () -> Date
  private var updates: Task<Void, Never>?

  init(defaults: UserDefaults = .standard, now: @escaping () -> Date = Date.init) {
    self.defaults = defaults
    self.now = now
  }

  deinit { updates?.cancel() }

  /// Calls `changed` when a purchase changes outside of `buy`, such as one that
  /// was approved later. Only the first call counts.
  func listen(_ changed: @escaping () -> Void) {
    guard updates == nil else { return }
    updates = Task { [weak self] in
      for await update in Transaction.updates {
        guard case .verified(let transaction) = update else { continue }
        await transaction.finish()
        if self == nil { return }
        changed()
      }
    }
  }

  func load() -> [String: Any]? { defaults.dictionary(forKey: "pro") }

  func save(_ record: [String: Any]) { defaults.set(record, forKey: "pro") }

  /// Dart's `StoreAnswer`. iOS knows this without a connection, and checks that
  /// it was signed by Apple.
  func owned() async -> [String: Any] {
    var ids = Set<String>()
    for await entitlement in Transaction.currentEntitlements {
      guard case .verified(let transaction) = entitlement else { continue }
      ids.insert(transaction.productID)
    }
    ids.formIntersection(Self.products.map(\.value))
    let owned = ids.contains(Self.lifetime) ? "lifetime" : ids.isEmpty ? "nothing" : "subscription"
    // The store can't be asked about a purchase that waits for approval, and
    // doesn't say if it was refused.
    let asked = defaults.object(forKey: "proAskedAt") as? Date
    let waited = asked.map { now().timeIntervalSince($0) }
    let pending = ids.isEmpty && waited.map { (0..<Self.approvalTime).contains($0) } ?? false
    if !pending { defaults.removeObject(forKey: "proAskedAt") }
    return ["owned": owned, "pending": pending, "settled": !pending]
  }

  /// Only what is in `plans`. Throws if the store can't be reached.
  func offers(_ plans: [String]) async throws -> [[String: Any]] {
    let wanted = Self.products.filter { plans.contains($0.key) }
    let found = try await Product.products(for: wanted.map(\.value))
    var offers: [[String: Any]] = []
    for (plan, id) in wanted {
      guard let product = found.first(where: { $0.id == id }) else { continue }
      var offer: [String: Any] = ["plan": plan, "price": product.displayPrice]
      if let trial = await trial(of: product) { offer["trial"] = trial }
      offers.append(offer)
    }
    return offers
  }

  /// How long it is free at first, as an ISO 8601 period. Nil if it isn't, also
  /// because this user had it before.
  private func trial(of product: Product) async -> String? {
    guard let subscription = product.subscription,
      let offer = subscription.introductoryOffer, offer.paymentMode == .freeTrial,
      await subscription.isEligibleForIntroOffer
    else { return nil }
    let unit: String
    switch offer.period.unit {
    case .day: unit = "D"
    case .week: unit = "W"
    case .month: unit = "M"
    case .year: unit = "Y"
    @unknown default: return nil
    }
    return "P\(offer.period.value)\(unit)"
  }

  /// Opens Apple's own screen, on top of the app.
  func buy(_ plan: String) async -> BuyResult {
    guard let id = Self.products.first(where: { $0.key == plan })?.value,
      let product = try? await Product.products(for: [id]).first,
      let result = try? await product.purchase()
    else { return .failed }
    switch result {
    case .success(.verified(let transaction)):
      await transaction.finish()
      return .bought
    case .success(.unverified): return .failed
    case .userCancelled: return .cancelled
    case .pending:
      defaults.set(now(), forKey: "proAskedAt")
      return .pending
    @unknown default: return .failed
    }
  }
}
