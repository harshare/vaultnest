import Foundation

/// `BackupRemote` on the Google Drive REST API, in the app's own hidden folder
/// (`appDataFolder`). What `DriveRemote.kt` is on Android. Plain HTTPS, without
/// Google's libraries.
///
/// Large files are uploaded in pieces. The address of a started upload is kept
/// in `resumeFile`, so that it continues where it stopped, even after a restart.
/// Google forgets it after a week.
///
/// Nothing is logged, and no error text leaves this class.
final class DriveRemote: BackupRemote {
  /// Access tokens for the user's Drive.
  protocol Tokens {
    /// Nil if the user has to sign in. Throws if offline.
    func get(cancelled: () -> Bool) throws -> String?
    /// Google refused `token`: don't return it again.
    func invalidate(_ token: String)
  }

  static let base = "https://www.googleapis.com"
  private static let small: UInt64 = 4 << 20
  private static let retries = 3
  /// "Resume Incomplete".
  private static let resume = 308

  private let tokens: Tokens
  private let resumeFile: URL
  private let onProgress: (UInt64, UInt64) -> Void
  private let pieceSize: UInt64
  private let retryDelay: TimeInterval

  private let lock = NSLock()
  private var stopped = false

  private var token: String?
  private var done: UInt64 = 0
  private var total: UInt64 = 0

  init(
    _ tokens: Tokens, resumeFile: URL, pieceSize: UInt64 = 8 << 20, retryDelay: TimeInterval = 1,
    onProgress: @escaping (UInt64, UInt64) -> Void = { _, _ in }
  ) {
    self.tokens = tokens
    self.resumeFile = resumeFile
    self.pieceSize = pieceSize
    self.retryDelay = retryDelay
    self.onProgress = onProgress
  }

  /// Stops a running transfer within moments. Callable from any thread.
  func cancel() { lock.withLock { stopped = true } }

  var isCancelled: Bool { lock.withLock { stopped } }

  func progress(done: UInt64, total: UInt64) {
    self.done = done
    self.total = total
    onProgress(done, total)
  }

  // MARK: - Files

  func list() throws -> [StoredFile] {
    struct Page: Decodable {
      struct File: Decodable {
        var id: String
        var name: String
        var size: String?
      }
      var nextPageToken: String?
      var files: [File]
    }
    var found: [StoredFile] = []
    var next: String?
    repeat {
      var query = [
        "spaces": "appDataFolder", "pageSize": "1000", "fields": "nextPageToken,files(id,name,size)",
      ]
      query["pageToken"] = next
      let reply = try expectOk(request("GET", Self.address("/drive/v3/files", query)))
      guard let page = try? JSONDecoder().decode(Page.self, from: reply.body) else {
        throw BackupFailure.failed
      }
      found += page.files.map {
        StoredFile(id: $0.id, name: $0.name, size: $0.size.flatMap(UInt64.init) ?? 0)
      }
      next = page.nextPageToken
    } while next != nil
    return found
  }

  func upload(name: String, path: String) throws {
    guard let file = FileHandle(forReadingAtPath: path) else { throw BackupFailure.unavailable }
    defer { try? file.close() }
    let size = try Self.reading { try file.seekToEnd() }
    if size <= Self.small {
      try uploadSmall(name, file, size)
    } else {
      try uploadLarge(name, file, size)
    }
  }

  func download(id: String, path: String, max: UInt64) throws {
    guard FileManager.default.createFile(atPath: path, contents: nil),
      let file = FileHandle(forWritingAtPath: path)
    else { throw BackupFailure.failed }
    defer { try? file.close() }
    var copied: UInt64 = 0
    let reply = try request(
      "GET", Self.address("/drive/v3/files/\(Self.encode(id))", ["alt": "media"]),
      receive: { part in
        copied += UInt64(part.count)
        guard copied <= max else { throw BackupFailure.failed }
        try file.write(contentsOf: part)
        self.report(copied)
      },
      restart: {
        copied = 0
        try file.truncate(atOffset: 0)
      })
    try expectOk(reply)
  }

  func delete(id: String) throws {
    let reply = try request("DELETE", Self.address("/drive/v3/files/\(Self.encode(id))"))
    if reply.code != 404 { try expectOk(reply) }
  }

  // MARK: - Uploads

  /// One request with the file and its name.
  private func uploadSmall(_ name: String, _ file: FileHandle, _ size: UInt64) throws {
    let boundary = "vaultberry-part"
    var body = Data(
      "--\(boundary)\r\nContent-Type: application/json; charset=UTF-8\r\n\r\n".utf8)
    body += Self.metadata(name)
    body += Data("\r\n--\(boundary)\r\nContent-Type: application/octet-stream\r\n\r\n".utf8)
    body += try Self.piece(of: file, at: 0, size)
    body += Data("\r\n--\(boundary)--\r\n".utf8)
    let reply = try request(
      "POST",
      Self.address("/upload/drive/v3/files", ["uploadType": "multipart", "fields": "id"]),
      ["Content-Type": "multipart/related; boundary=\(boundary)"], body: body,
      sent: { self.report(min($0, size)) })
    try expectOk(reply)
  }

  private struct Started: Codable {
    var name: String
    var size: UInt64
    var url: String
  }

  private func uploadLarge(_ name: String, _ file: FileHandle, _ size: UInt64) throws {
    var address = savedUpload(name, size)
    var sent: UInt64 = 0
    if let saved = address {
      let reply = try request("PUT", saved, ["Content-Range": "bytes */\(size)"], body: Data())
      if (200..<300).contains(reply.code) { return forgetUpload() }
      // Otherwise it has expired: start again.
      if reply.code == Self.resume { sent = Self.received(reply) } else { address = nil }
    }
    let target: URL
    if let address {
      target = address
    } else {
      let reply = try expectOk(
        request(
          "POST",
          Self.address("/upload/drive/v3/files", ["uploadType": "resumable", "fields": "id"]),
          [
            "Content-Type": "application/json; charset=UTF-8",
            "X-Upload-Content-Type": "application/octet-stream",
            "X-Upload-Content-Length": "\(size)",
          ], body: Self.metadata(name)))
      guard let started = reply.header("Location").flatMap(Self.googles) else {
        throw BackupFailure.failed
      }
      target = started
      // Without it, the upload starts again after an interruption.
      try? JSONEncoder().encode(Started(name: name, size: size, url: started.absoluteString))
        .write(to: resumeFile, options: .atomic)
    }
    while true {
      let start = sent
      guard start < size else { throw BackupFailure.unavailable }
      let length = min(pieceSize, size - start)
      let reply = try request(
        "PUT", target, ["Content-Range": "bytes \(start)-\(start + length - 1)/\(size)"],
        body: Self.piece(of: file, at: start, length), sent: { self.report(start + $0) })
      if reply.code == 404 {
        // Expired meanwhile. The next run starts it again.
        forgetUpload()
        throw BackupFailure.unavailable
      }
      if reply.code != Self.resume {
        try expectOk(reply)
        return forgetUpload()
      }
      sent = Self.received(reply)
      // Never loop without getting anywhere.
      if sent <= start { throw BackupFailure.unavailable }
    }
  }

  /// The address of an upload of this very file that was cut short.
  private func savedUpload(_ name: String, _ size: UInt64) -> URL? {
    guard let data = try? Data(contentsOf: resumeFile),
      let saved = try? JSONDecoder().decode(Started.self, from: data),
      saved.name == name, saved.size == size
    else { return nil }
    return Self.googles(saved.url)
  }

  private func forgetUpload() { try? FileManager.default.removeItem(at: resumeFile) }

  /// The token goes along, so only ever to Google.
  private static func googles(_ address: String) -> URL? {
    address.hasPrefix(base + "/") ? URL(string: address) : nil
  }

  /// How many bytes Google has, from "Range: bytes=0-1234".
  private static func received(_ reply: Connection.Reply) -> UInt64 {
    let last = reply.header("Range")?.split(separator: "-").last
    return last.flatMap { UInt64($0) }.map { $0 + 1 } ?? 0
  }

  private static func metadata(_ name: String) -> Data {
    struct Metadata: Encodable {
      var name: String
      var parents = ["appDataFolder"]
    }
    return (try? JSONEncoder().encode(Metadata(name: name))) ?? Data()
  }

  private static func piece(of file: FileHandle, at start: UInt64, _ length: UInt64) throws -> Data {
    let data = try reading {
      try file.seek(toOffset: start)
      return try file.read(upToCount: Int(length)) ?? Data()
    }
    // Shorter than when we started: the item was deleted.
    guard UInt64(data.count) == length else { throw BackupFailure.unavailable }
    return data
  }

  private static func reading<T>(_ action: () throws -> T) throws -> T {
    do { return try action() } catch { throw BackupFailure.unavailable }
  }

  // MARK: - Requests

  /// Sends a request. A refused token is renewed once, and temporary failures
  /// are tried again a few times.
  private func request(
    _ method: String, _ url: URL, _ headers: [String: String] = [:], body: Data? = nil,
    sent: ((UInt64) -> Void)? = nil, receive: ((Data) throws -> Void)? = nil,
    restart: () throws -> Void = {}
  ) throws -> Connection.Reply {
    var renewed = false
    var attempt = 0
    while true {
      if isCancelled { throw BackupFailure.stopped }
      if token == nil { token = try tokens.get { self.isCancelled } }
      guard let current = token else { throw BackupFailure.signIn }
      var request = URLRequest(url: url)
      request.httpMethod = method
      for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
      request.setValue("Bearer \(current)", forHTTPHeaderField: "Authorization")
      try restart()
      let reply = try Connection(request, body: body, sent: sent, receive: receive)
        .run { self.isCancelled }
      if reply.code == 401, !renewed {
        renewed = true
        token = nil
        tokens.invalidate(current)
      } else if Self.isTemporary(reply), attempt < Self.retries {
        Thread.sleep(forTimeInterval: retryDelay * Double(1 << attempt))
        attempt += 1
      } else {
        return reply
      }
    }
  }

  @discardableResult
  private func expectOk(_ reply: Connection.Reply) throws -> Connection.Reply {
    if (200..<300).contains(reply.code) { return reply }
    if Self.isTemporary(reply) { throw BackupFailure.unavailable }
    if reply.code == 401 { throw BackupFailure.signIn }
    switch Self.reason(reply) {
    case "storageQuotaExceeded": throw BackupFailure.full
    case "insufficientPermissions", "insufficientFilePermissions": throw BackupFailure.signIn
    default: throw BackupFailure.failed
    }
  }

  private static func isTemporary(_ reply: Connection.Reply) -> Bool {
    reply.code == 429 || reply.code >= 500
      || ["rateLimitExceeded", "userRateLimitExceeded"].contains(reason(reply))
  }

  private static func reason(_ reply: Connection.Reply) -> String? {
    struct Answer: Decodable {
      struct Problem: Decodable {
        struct Part: Decodable { var reason: String? }
        var errors: [Part]?
      }
      var error: Problem
    }
    return (try? JSONDecoder().decode(Answer.self, from: reply.body))?.error.errors?.first?.reason
  }

  private func report(_ ofThisFile: UInt64) { onProgress(min(done + ofThisFile, total), total) }

  private static func address(_ path: String, _ query: [String: String] = [:]) -> URL {
    var parts = URLComponents(string: base)!
    parts.percentEncodedPath = path
    if !query.isEmpty {
      parts.queryItems = query.sorted { $0.key < $1.key }.map(URLQueryItem.init)
      // URLComponents leaves "+" as it is, which means a space here.
      parts.percentEncodedQuery = parts.percentEncodedQuery?
        .replacingOccurrences(of: "+", with: "%2B")
    }
    return parts.url!
  }

  private static func encode(_ text: String) -> String {
    text.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
  }
}

/// One HTTPS request, for code that waits for the answer on its own thread.
/// Keeps no cookies or cache, and sends nothing about the phone.
final class Connection: NSObject, URLSessionDataDelegate {
  struct Reply {
    var code: Int
    var body: Data
    var header: (String) -> String?
  }

  private static let session = URLSession(configuration: configuration())
  #if DEBUG
    /// For tests: a protocol class that answers instead of the network.
    static var standIn: URLSession?
  #endif

  static func configuration() -> URLSessionConfiguration {
    let configuration = URLSessionConfiguration.ephemeral
    configuration.urlCache = nil
    configuration.httpCookieStorage = nil
    configuration.urlCredentialStorage = nil
    configuration.timeoutIntervalForRequest = 30
    // The default names the app's and iOS's versions and the language.
    configuration.httpAdditionalHeaders = ["User-Agent": "vault", "Accept-Language": "en"]
    return configuration
  }

  private let request: URLRequest
  private let body: Data?
  private let sent: ((UInt64) -> Void)?
  private let receive: ((Data) throws -> Void)?
  private let finished = DispatchSemaphore(value: 0)
  private var response: HTTPURLResponse?
  private var content = Data()
  private var problem: Error?

  init(
    _ request: URLRequest, body: Data? = nil, sent: ((UInt64) -> Void)? = nil,
    receive: ((Data) throws -> Void)? = nil
  ) {
    self.request = request
    self.body = body
    self.sent = sent
    self.receive = receive
  }

  /// Throws `BackupFailure`: `stopped` soon after `cancelled` says so.
  func run(cancelled: () -> Bool) throws -> Reply {
    var session = Self.session
    #if DEBUG
      session = Self.standIn ?? session
    #endif
    let task =
      body.map { session.uploadTask(with: request, from: $0) } ?? session.dataTask(with: request)
    task.delegate = self
    task.resume()
    while finished.wait(timeout: .now() + 0.2) == .timedOut {
      if cancelled() { task.cancel() }
    }
    if cancelled() { throw BackupFailure.stopped }
    // From `receive`: more than was expected, or the phone is full.
    if let problem { throw problem as? BackupFailure ?? .failed }
    guard let response, task.error == nil else { throw BackupFailure.unavailable }
    return Reply(code: response.statusCode, body: content) {
      response.value(forHTTPHeaderField: $0)
    }
  }

  func urlSession(
    _ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
    completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
  ) {
    self.response = response as? HTTPURLResponse
    completionHandler(.allow)
  }

  func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
    guard problem == nil else { return }
    do {
      if let receive, (200..<300).contains(response?.statusCode ?? 0) {
        try receive(data)
      } else {
        // Answers are small, except the list of files.
        guard content.count + data.count < 16 << 20 else { throw BackupFailure.failed }
        content += data
      }
    } catch {
      problem = error
      dataTask.cancel()
    }
  }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
    totalBytesSent: Int64, totalBytesExpectedToSend: Int64
  ) {
    sent?(UInt64(max(0, totalBytesSent)))
  }

  /// 308 means "go on" to Drive, and a token must not follow a redirect.
  func urlSession(
    _ session: URLSession, task: URLSessionTask,
    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
    completionHandler: @escaping (URLRequest?) -> Void
  ) { completionHandler(nil) }

  func urlSession(
    _ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?
  ) { finished.signal() }
}
