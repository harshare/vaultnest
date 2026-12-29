import StoreKit
import StoreKitTest
import XCTest

@testable import Runner

/// Buying Pro, against Apple's test store on this machine. It takes no money and
/// needs no account.
@MainActor
final class ProPurchasesTests: XCTestCase {
  private var session: SKTestSession!
  private var defaults: UserDefaults!
  private var time = Date()

  override func setUp() async throws {
    session = try SKTestSession(configurationFileNamed: "Products")
    session.resetToDefaultState()
    session.disableDialogs = true
    session.clearTransactions()
    defaults = UserDefaults(suiteName: "ProPurchasesTests")
    defaults.removePersistentDomain(forName: "ProPurchasesTests")
    // The store forgets the last test's purchases a little later.
    let store = purchases()
    try await waitUntil { await store.owned()["owned"] as? String == "nothing" }
  }

  override func tearDown() async throws {
    session.clearTransactions()
  }

  private func purchases() -> ProPurchases {
    ProPurchases(defaults: defaults, now: { self.time })
  }

  private func expect(
    _ purchases: ProPurchases, _ owned: String, pending: Bool = false, line: UInt = #line
  ) async {
    let answer = await purchases.owned()
    XCTAssertEqual(answer["owned"] as? String, owned, line: line)
    XCTAssertEqual(answer["pending"] as? Bool, pending, line: line)
    XCTAssertEqual(answer["settled"] as? Bool, !pending, line: line)
  }

  func testBuysOnceAndKeepsIt() async throws {
    let store = purchases()
    await expect(store, "nothing")
    let offers = try await store.offers(["lifetime"])
    XCTAssertEqual(offers.map { $0["plan"] as? String }, ["lifetime"])
    XCTAssertEqual(offers.first?["price"] as? String, "£34.99")
    XCTAssertNil(offers.first?["trial"])

    let result = await store.buy("lifetime")
    XCTAssertEqual(result, .bought)
    await expect(store, "lifetime")
    // Such as after the app was installed again.
    defaults.removePersistentDomain(forName: "ProPurchasesTests")
    await expect(purchases(), "lifetime")
    // Finished, or the store would report it again at every start.
    for await _ in Transaction.unfinished { XCTFail("unfinished") }
  }

  func testARefundTakesItBack() async throws {
    let store = purchases()
    _ = await store.buy("lifetime")
    let bought = try XCTUnwrap(session.allTransactions().first)
    try session.refundTransaction(identifier: bought.identifier)
    try await waitUntil { await store.owned()["owned"] as? String == "nothing" }
  }

  func testSubscriptionsAndTheirTrial() async throws {
    let store = purchases()
    let offers = try await store.offers(["lifetime", "yearly", "monthly"])
    XCTAssertEqual(offers.map { $0["plan"] as? String }, ["monthly", "yearly", "lifetime"])
    XCTAssertEqual(offers.map { $0["trial"] as? String }, [nil, "P1W", nil])
    let result = await store.buy("yearly")
    XCTAssertEqual(result, .bought)
    await expect(store, "subscription")
    _ = await store.buy("lifetime")
    await expect(store, "lifetime")
  }

  func testWaitsForApproval() async throws {
    session.askToBuyEnabled = true
    let store = purchases()
    var changes = 0
    store.listen { changes += 1 }
    let result = await store.buy("lifetime")
    XCTAssertEqual(result, .pending)
    await expect(store, "nothing", pending: true)

    let asked = try XCTUnwrap(session.allTransactions().first)
    try session.approveAskToBuyTransaction(identifier: asked.identifier)
    try await waitUntil { changes > 0 }
    await expect(store, "lifetime")
  }

  func testStopsWaitingAfterADay() async throws {
    session.askToBuyEnabled = true
    let store = purchases()
    _ = await store.buy("lifetime")
    time += 23 * 60 * 60
    await expect(store, "nothing", pending: true)
    time += 2 * 60 * 60
    await expect(store, "nothing")
  }

  func testAFailedPurchaseIsNoPurchase() async throws {
    let store = purchases()
    // There is something to buy, so it is the purchase that fails.
    let offers = try await store.offers(["lifetime"])
    XCTAssertEqual(offers.count, 1)
    session.failTransactionsEnabled = true
    let result = await store.buy("lifetime")
    XCTAssertEqual(result, .failed)
    await expect(store, "nothing")
    let unknown = await store.buy("free")
    XCTAssertEqual(unknown, .failed)
  }

  func testRemembersWhatDartSaves() {
    let store = purchases()
    XCTAssertNil(store.load())
    store.save(["owned": "lifetime", "confirmedAt": Int64(1_798_000_000_000), "askAgain": false])
    let saved = purchases().load()
    XCTAssertEqual(saved?["owned"] as? String, "lifetime")
    XCTAssertEqual(saved?["confirmedAt"] as? Int64, 1_798_000_000_000)
    XCTAssertEqual(saved?["askAgain"] as? Bool, false)
  }

  private func waitUntil(_ condition: () async -> Bool) async throws {
    for _ in 0..<50 {
      if await condition() { return }
      try await Task.sleep(nanoseconds: 100_000_000)
    }
    XCTFail("timed out")
  }
}
