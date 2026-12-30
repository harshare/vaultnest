#if DEBUG
  import Foundation

  /// A small imitation of Google Drive and of Google's sign-in, in memory, so
  /// that backup can be tested without an account or a network. For
  /// `DriveRemoteTests.swift` and `integration_test/backup_test.dart`.
  final class FakeDrive {
    struct File {
      var id: String
      var name: String
      var parents: [String]
      var data: Data
    }
    struct Upload {
      var name: String
      var parents: [String]
      var size: Int
      var data = Data()
    }

    static private(set) var shared = FakeDrive()

    /// Answers every request of `Connection` from now on.
    static func install() {
      shared = FakeDrive()
      let configuration = Connection.configuration()
      configuration.protocolClasses = [Answering.self]
      Connection.standIn = URLSession(configuration: configuration)
      DriveAccess.forget()
    }

    private let lock = NSLock()
    private var nextId = 0
    private var stored: [File] = []
    var files: [File] { lock.withLock { stored } }
    var uploads: [String: Upload] = [:]

    /// Method and address of every request.
    var log: [String] = []
    /// Given instead of an answer: a status, and Google's reason.
    var errors: [(Int, String)] = []
    /// Fails each piece of an upload that starts here.
    var failPieceAt: Int?
    var offline = false
    var pageSize = 1000
    /// Tokens that are refused. The sign-in gives out token0, token1 and so on.
    var refused: Set<String> = []
    var tokensGiven = 0
    /// The user withdrew the permission.
    var withdrawn = false

    func add(_ name: String, _ data: Data) {
      lock.withLock { keep(File(id: "", name: name, parents: ["appDataFolder"], data: data)) }
    }

    /// Replaces a stored file's content.
    func damage(_ id: String, _ data: Data) {
      lock.withLock {
        for i in stored.indices where stored[i].id == id { stored[i].data = data }
      }
    }

    private func keep(_ file: File) {
      var file = file
      file.id = "id\(nextId)"
      nextId += 1
      stored.append(file)
    }

    typealias Answer = (code: Int, headers: [String: String], body: Data)

    fileprivate func answer(_ request: URLRequest, _ body: Data) -> Answer? {
      lock.withLock {
        if offline { return nil }
        let url = request.url!
        if url.host == "oauth2.googleapis.com" { return token() }
        log.append("\(request.httpMethod!) \(url.absoluteString)")
        let token = request.value(forHTTPHeaderField: "Authorization")?.dropFirst("Bearer ".count)
        guard url.host == "www.googleapis.com", let token, token.hasPrefix("token"),
          !refused.contains(String(token))
        else { return problem(401, "authError") }
        if !errors.isEmpty {
          let (code, reason) = errors.removeFirst()
          return problem(code, reason)
        }
        return drive(request, url, body)
      }
    }

    private func token() -> Answer {
      if withdrawn { return (400, [:], Data(#"{"error":"invalid_grant"}"#.utf8)) }
      defer { tokensGiven += 1 }
      return json([
        "access_token": "token\(tokensGiven)", "expires_in": 3600, "refresh_token": "permission",
        "scope": "https://www.googleapis.com/auth/drive.appdata",
      ])
    }

    private func drive(_ request: URLRequest, _ url: URL, _ body: Data) -> Answer {
      let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
      let value = { (name: String) in query.first { $0.name == name }?.value }
      let id = url.lastPathComponent
      switch (request.httpMethod!, url.path) {
      case ("GET", "/drive/v3/files"):
        guard value("spaces") == "appDataFolder" else { return problem(400, "") }
        let start = value("pageToken").flatMap(Int.init) ?? 0
        let page = stored.dropFirst(start).prefix(pageSize)
        var reply: [String: Any] = [
          "files": page.map { ["id": $0.id, "name": $0.name, "size": "\($0.data.count)"] }
        ]
        if start + pageSize < stored.count { reply["nextPageToken"] = "\(start + pageSize)" }
        return json(reply)
      case ("GET", _):
        guard let file = stored.first(where: { $0.id == id }) else { return problem(404, "notFound") }
        return (200, ["Content-Length": "\(file.data.count)"], file.data)
      case ("DELETE", _):
        guard stored.contains(where: { $0.id == id }) else { return problem(404, "notFound") }
        stored.removeAll { $0.id == id }
        return (204, [:], Data())
      case ("POST", _) where value("uploadType") == "multipart": return multipart(body)
      case ("POST", _):
        guard let (name, parents) = metadata(body),
          let size = request.value(forHTTPHeaderField: "X-Upload-Content-Length").flatMap(Int.init)
        else { return problem(400, "") }
        let address = "\(DriveRemote.base)/upload/\(uploads.count)"
        uploads[address] = Upload(name: name, parents: parents, size: size)
        return (200, ["Location": address], Data())
      case ("PUT", _): return piece(request, url.absoluteString, body)
      default: return problem(400, "")
      }
    }

    private func multipart(_ body: Data) -> Answer {
      let blank = Data("\r\n\r\n".utf8)
      let mark = Data("\r\n--vaultberry-part".utf8)
      guard let first = body.range(of: blank),
        let middle = body.range(of: mark, in: first.upperBound..<body.endIndex),
        let second = body.range(of: blank, in: middle.upperBound..<body.endIndex),
        let end = body.range(of: mark, options: .backwards),
        let (name, parents) = metadata(body[first.upperBound..<middle.lowerBound])
      else { return problem(400, "") }
      let content = Data(body[second.upperBound..<end.lowerBound])
      keep(File(id: "", name: name, parents: parents, data: content))
      return json(["id": "x"])
    }

    private func piece(_ request: URLRequest, _ address: String, _ body: Data) -> Answer {
      guard var upload = uploads[address] else { return problem(404, "notFound") }
      let range = request.value(forHTTPHeaderField: "Content-Range") ?? ""
      if !range.hasPrefix("bytes */") {
        let start = Int(range.dropFirst("bytes ".count).prefix { $0 != "-" })
        guard start == upload.data.count else { return problem(400, "") }
        if start == failPieceAt { return problem(503, "backendError") }
        upload.data += body
        uploads[address] = upload
      }
      if upload.data.count == upload.size {
        uploads[address] = nil
        keep(File(id: "", name: upload.name, parents: upload.parents, data: upload.data))
        return json(["id": "x"])
      }
      let received = upload.data.isEmpty ? [:] : ["Range": "bytes=0-\(upload.data.count - 1)"]
      return (308, received, Data())
    }

    private func metadata(_ data: Data) -> (String, [String])? {
      let fields = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
      guard let name = fields?["name"] as? String, let parents = fields?["parents"] as? [String]
      else { return nil }
      return (name, parents)
    }

    private func json(_ value: [String: Any]) -> Answer {
      (200, [:], (try? JSONSerialization.data(withJSONObject: value)) ?? Data())
    }

    private func problem(_ code: Int, _ reason: String) -> Answer {
      var answer = json(["error": ["errors": [["reason": reason]]]])
      answer.code = code
      return answer
    }

    private final class Answering: URLProtocol {
      override class func canInit(with request: URLRequest) -> Bool { true }
      override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
      override func stopLoading() {}

      override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
          stream.open()
          var buffer = [UInt8](repeating: 0, count: 64 * 1024)
          while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 {
            body += buffer[..<count]
          }
          stream.close()
        }
        guard let answer = FakeDrive.shared.answer(request, body),
          let response = HTTPURLResponse(
            url: request.url!, statusCode: answer.code, httpVersion: "HTTP/1.1",
            headerFields: answer.headers)
        else {
          client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
          return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: answer.body)
        client?.urlProtocolDidFinishLoading(self)
      }
    }
  }
#endif
