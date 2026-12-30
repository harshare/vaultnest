import XCTest

@testable import Runner

/// `DriveRemote` and `DriveAccess` against a small imitation of Google.
final class DriveRemoteTests: XCTestCase {
  private static let piece = 1 << 20
  private static let large = 5 * piece + 123

  private final class Tokens: DriveRemote.Tokens {
    var next = ["token"]
    var refused: [String] = []
    func get(cancelled: () -> Bool) -> String? { next.isEmpty ? nil : next.removeFirst() }
    func invalidate(_ token: String) { refused.append(token) }
  }

  private var folder: URL!
  private var resume: URL { folder.appendingPathComponent("resume") }
  private var drive: FakeDrive { .shared }

  override func setUpWithError() throws {
    folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    FakeDrive.install()
  }

  override func tearDownWithError() throws {
    Connection.standIn = nil
    DriveAccess.forget()
    try FileManager.default.removeItem(at: folder)
  }

  private func remote(
    _ tokens: DriveRemote.Tokens = Tokens(),
    _ onProgress: @escaping (UInt64, UInt64) -> Void = { _, _ in }
  ) -> DriveRemote {
    DriveRemote(
      tokens, resumeFile: resume, pieceSize: UInt64(Self.piece), retryDelay: 0.001,
      onProgress: onProgress)
  }

  private func file(_ size: Int) throws -> (path: String, data: Data) {
    let data = Data((0..<size).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ $0 / 256) })
    let url = folder.appendingPathComponent(UUID().uuidString)
    try data.write(to: url)
    return (url.path, data)
  }

  private func assertFails(
    _ reason: BackupFailure, line: UInt = #line, _ action: () throws -> Void
  ) {
    XCTAssertThrowsError(try action(), line: line) {
      XCTAssertEqual($0 as? BackupFailure, reason, line: line)
    }
  }

  func testSmallAndLargeFilesComeBackAsTheyWere() throws {
    for size in [0, 1, 100_000, 4 << 20, Self.large, 5 * Self.piece] {
      let (path, data) = try file(size)
      try remote().upload(name: "f\(size)", path: path)
      let stored = try XCTUnwrap(drive.files.first { $0.name == "f\(size)" })
      XCTAssertTrue(stored.data == data, "\(size)")
      XCTAssertEqual(stored.parents, ["appDataFolder"])
      let back = folder.appendingPathComponent("back")
      try remote().download(id: stored.id, path: back.path, max: UInt64(size))
      XCTAssertTrue(try Data(contentsOf: back) == data, "\(size)")
    }
    XCTAssertFalse(FileManager.default.fileExists(atPath: resume.path))
  }

  func testListsEveryPage() throws {
    drive.pageSize = 2
    for i in 0..<5 { drive.add("name\(i)", Data(count: i)) }
    XCTAssertEqual(
      try remote().list(),
      (0..<5).map { StoredFile(id: "id\($0)", name: "name\($0)", size: UInt64($0)) })
    XCTAssertEqual(drive.log.count, 3)
  }

  func testAnInterruptedUploadContinuesWhereItStopped() throws {
    let (path, data) = try file(Self.large)
    drive.failPieceAt = 2 * Self.piece
    assertFails(.unavailable) { try remote().upload(name: "big", path: path) }
    XCTAssertTrue(drive.files.isEmpty)

    drive.failPieceAt = nil
    drive.log = []
    try remote().upload(name: "big", path: path)
    XCTAssertTrue(drive.files.first?.data == data)
    XCTAssertFalse(drive.log.contains { $0.hasPrefix("POST") }, "not started again")
    XCTAssertEqual(drive.log.count, 1 + 4)
  }

  func testAnUploadThatGoogleForgotStartsAgain() throws {
    let (path, data) = try file(Self.large)
    drive.failPieceAt = Self.piece
    assertFails(.unavailable) { try remote().upload(name: "big", path: path) }
    drive.failPieceAt = nil
    drive.uploads = [:]
    try remote().upload(name: "big", path: path)
    XCTAssertTrue(drive.files.first?.data == data)
  }

  func testAnotherFileNeverContinuesItAndTheTokenGoesOnlyToGoogle() throws {
    drive.failPieceAt = Self.piece
    assertFails(.unavailable) { try remote().upload(name: "big", path: file(Self.large).path) }
    drive.failPieceAt = nil
    let (path, data) = try file(Self.large + 1)
    try remote().upload(name: "other", path: path)
    XCTAssertTrue(drive.files.first?.data == data)

    for address in ["https://evil.example/", "https://www.googleapis.com.evil.example/"] {
      try Data(#"{"name":"x","size":\#(Self.large),"url":"\#(address)"}"#.utf8).write(to: resume)
      try remote().upload(name: "x", path: file(Self.large).path)
    }
    XCTAssertFalse(drive.log.contains { $0.contains("evil") })
  }

  func testTemporaryFailuresAreTriedAgain() throws {
    drive.add("a", Data(count: 3))
    drive.errors = [(503, "backendError"), (403, "userRateLimitExceeded"), (429, "")]
    XCTAssertEqual(try remote().list().count, 1)
    drive.errors = Array(repeating: (500, ""), count: 20)
    assertFails(.unavailable) { _ = try remote().list() }
    drive.errors = []
    drive.offline = true
    assertFails(.unavailable) { _ = try remote().list() }
  }

  func testAnExpiredTokenIsRenewedOnce() throws {
    let tokens = Tokens()
    drive.refused = ["token-old"]
    tokens.next = ["token-old", "token-new"]
    XCTAssertEqual(try remote(tokens).list(), [])
    XCTAssertEqual(tokens.refused, ["token-old"])
    tokens.next = ["token-old", "token-old"]
    assertFails(.signIn) { _ = try remote(tokens).list() }
    tokens.next = []
    assertFails(.signIn) { _ = try remote(tokens).list() }
  }

  func testSaysWhatTheUserHasToSolve() throws {
    let path = try file(10).path
    for (code, reason, failure) in [
      (403, "storageQuotaExceeded", BackupFailure.full),
      (403, "insufficientPermissions", .signIn), (400, "badRequest", .failed),
    ] {
      drive.errors = [(code, reason)]
      assertFails(failure) { try remote().upload(name: "a", path: path) }
    }
  }

  func testADownloadStopsWhenItIsLongerThanExpected() throws {
    drive.add("a", Data(count: 1_000_000))
    let back = folder.appendingPathComponent("back")
    assertFails(.failed) { try remote().download(id: "id0", path: back.path, max: 999_999) }
    let size = try FileManager.default.attributesOfItem(atPath: back.path)[.size] as? Int
    XCTAssertLessThan(size ?? .max, 1_000_000)
    assertFails(.failed) { try remote().download(id: "none", path: back.path, max: 1) }
  }

  func testDeletingWhatIsGoneIsNoError() throws {
    drive.add("a", Data())
    try remote().delete(id: "id0")
    try remote().delete(id: "id0")
    XCTAssertTrue(drive.files.isEmpty)
  }

  func testStopsWhenTold() throws {
    let (path, _) = try file(Self.large)
    let stopping = Box()
    let remote = remote(Tokens()) { _, _ in stopping.remote?.cancel() }
    stopping.remote = remote
    remote.progress(done: 0, total: 10)
    assertFails(.stopped) { try remote.upload(name: "big", path: path) }
    assertFails(.stopped) { _ = try remote.list() }
    XCTAssertTrue(drive.files.isEmpty)
  }

  private final class Box { weak var remote: DriveRemote? }

  // MARK: - Permission

  @MainActor
  private func signIn(chooseAccount: Bool = false) async -> Result<Bool, BackupFailure> {
    let access = DriveAccess()
    return await withCheckedContinuation { waiting in
      access.signIn(chooseAccount: chooseAccount) { answer in
        _ = access
        waiting.resume(returning: answer)
      }
    }
  }

  func testPermissionLastsUntilItIsWithdrawn() async throws {
    assertFails(.signIn) { _ = try self.remote(DriveAccess()).list() }
    let allowed = await signIn()
    XCTAssertEqual(allowed, .success(true))
    XCTAssertEqual(try remote(DriveAccess()).list(), [])

    // Refused: a new one comes without asking the user.
    drive.refused = ["token0"]
    XCTAssertEqual(try remote(DriveAccess()).list(), [])
    XCTAssertEqual(drive.tokensGiven, 2)

    drive.refused = ["token0", "token1"]
    drive.withdrawn = true
    assertFails(.signIn) { _ = try self.remote(DriveAccess()).list() }
    // It isn't tried again, so the user is asked.
    drive.withdrawn = false
    assertFails(.signIn) { _ = try self.remote(DriveAccess()).list() }
  }

  func testNoConnectionIsNotARefusal() async throws {
    _ = await signIn()
    drive.refused = ["token0"]
    drive.offline = true
    assertFails(.unavailable) { _ = try self.remote(DriveAccess()).list() }
    drive.offline = false
    XCTAssertEqual(try remote(DriveAccess()).list(), [])
    drive.offline = true
    let again = await signIn(chooseAccount: true)
    XCTAssertEqual(again, .failure(.unavailable))
  }
}
