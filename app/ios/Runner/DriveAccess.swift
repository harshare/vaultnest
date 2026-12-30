import AuthenticationServices
import CryptoKit
import Foundation
import Security

/// Permission to use the app's hidden folder in the user's Google Drive.
///
/// The app asks for `drive.appdata` only: it can't see any other file, and
/// doesn't learn the user's name or address. Google's own page in a system
/// window asks the user, and shares nothing with Safari. No Google library.
///
/// On Android, Google Play services keeps the permission. Here it is a token
/// in the Keychain, which stays on this phone. It opens only the encrypted
/// files. It works while the phone is locked, as backups do.
final class DriveAccess: NSObject, DriveRemote.Tokens {
  private static let scope = "https://www.googleapis.com/auth/drive.appdata"
  static let tokenAddress = "https://oauth2.googleapis.com/token"
  private static let lock = NSLock()
  private static var access: (token: String, until: Date)?

  // MARK: - The app's id at Google

  /// Such as `123-abc.apps.googleusercontent.com`. Not a secret. Empty in a
  /// build that isn't set up for backup.
  private static var client: String {
    #if DEBUG
      if Connection.standIn != nil { return "test.apps.googleusercontent.com" }
    #endif
    return Bundle.main.object(forInfoDictionaryKey: "GoogleClientID") as? String ?? ""
  }

  static var isAvailable: Bool { !client.isEmpty }

  /// Google sends the user back to the id, written backwards.
  private static var scheme: String {
    client.split(separator: ".").reversed().joined(separator: ".")
  }

  // MARK: - Tokens

  func get(cancelled: () -> Bool) throws -> String? {
    if let access = Self.lock.withLock({ Self.access }), access.until > Date() {
      return access.token
    }
    guard let permission = try Self.permission() else { return nil }
    let answer = try Self.ask(
      ["grant_type": "refresh_token", "refresh_token": permission], cancelled: cancelled)
    if answer == nil { Self.forget() }  // the user withdrew it
    return answer?.access_token
  }

  func invalidate(_ token: String) {
    Self.lock.withLock { if Self.access?.token == token { Self.access = nil } }
  }

  private struct Answer: Decodable {
    var access_token: String
    var expires_in: Double
    var refresh_token: String?
    var scope: String?
  }

  /// Nil if Google says that there is no permission.
  private static func ask(_ parameters: [String: String], cancelled: () -> Bool) throws -> Answer? {
    var form = URLComponents()
    form.queryItems = parameters.merging(["client_id": client]) { $1 }.map(URLQueryItem.init)
    var request = URLRequest(url: URL(string: tokenAddress)!)
    request.httpMethod = "POST"
    request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
    let body = form.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B") ?? ""
    let reply = try Connection(request, body: Data(body.utf8)).run(cancelled: cancelled)
    if reply.code == 429 || reply.code >= 500 { throw BackupFailure.unavailable }
    if reply.code != 200 {
      let problem = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
      // Anything else is a fault in how the app is set up, not the user's.
      if problem?["error"] as? String == "invalid_grant" { return nil }
      throw BackupFailure.failed
    }
    guard let answer = try? JSONDecoder().decode(Answer.self, from: reply.body) else {
      throw BackupFailure.failed
    }
    lock.withLock {
      access = (answer.access_token, Date().addingTimeInterval(answer.expires_in - 60))
    }
    return answer
  }

  // MARK: - Asking the user

  private var window: ASWebAuthenticationSession?

  /// Asks for permission, unless the user gave it before. Answers false if the
  /// user declined, and fails if Google can't be reached.
  @MainActor
  func signIn(chooseAccount: Bool, _ done: @escaping (Result<Bool, BackupFailure>) -> Void) {
    if !chooseAccount, let known = try? Self.permission(), !known.isEmpty {
      return done(.success(true))
    }
    guard Self.isAvailable, window == nil, let verifier = Self.random(), let state = Self.random()
    else { return done(.failure(.failed)) }
    #if DEBUG
      // There is nobody to ask.
      if Connection.standIn != nil {
        return finish(["code": "test", "code_verifier": verifier], done)
      }
    #endif
    let back = "\(Self.scheme):/signed-in"
    // Proves later that whoever has the code also asked for it (RFC 7636).
    let challenge = Self.base64(Data(SHA256.hash(data: Data(verifier.utf8))))
    var address = URLComponents(string: "https://accounts.google.com/o/oauth2/v2/auth")!
    address.queryItems = [
      "client_id": Self.client, "redirect_uri": back, "response_type": "code",
      "scope": Self.scope, "code_challenge": challenge, "code_challenge_method": "S256",
      "state": state, "prompt": chooseAccount ? "select_account consent" : "consent",
    ].map(URLQueryItem.init)
    let window = ASWebAuthenticationSession(
      url: address.url!, callbackURLScheme: Self.scheme
    ) { [weak self] url, _ in
      DispatchQueue.main.async {
        guard let self else { return }
        self.window = nil
        let items = url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false) }?.queryItems
        let value = { (name: String) in items?.first { $0.name == name }?.value }
        guard value("state") == state, let code = value("code") else { return done(.success(false)) }
        self.finish(
          [
            "code": code, "code_verifier": verifier, "redirect_uri": back,
          ], done)
      }
    }
    window.presentationContextProvider = self
    // Leaves no Google sign-in in Safari, and uses none from there.
    window.prefersEphemeralWebBrowserSession = true
    self.window = window
    if !window.start() {
      self.window = nil
      done(.failure(.failed))
    }
  }

  /// Turns the code into a permission that lasts.
  private func finish(
    _ code: [String: String], _ done: @escaping (Result<Bool, BackupFailure>) -> Void
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let result = Result<Bool, Error> {
        let parameters = code.merging(["grant_type": "authorization_code"]) { $1 }
        guard let answer = try Self.ask(parameters, cancelled: { false }) else { return false }
        // The user can leave a box on Google's page unticked.
        guard let permission = answer.refresh_token,
          answer.scope?.split(separator: " ").contains(Substring(Self.scope)) == true
        else {
          Self.lock.withLock { Self.access = nil }
          return false
        }
        try Self.save(permission)
        return true
      }
      DispatchQueue.main.async { done(result.mapError { $0 as? BackupFailure ?? .failed }) }
    }
  }

  private static func random() -> String? {
    var bytes = [UInt8](repeating: 0, count: 32)
    guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
      return nil
    }
    return base64(Data(bytes))
  }

  private static func base64(_ data: Data) -> String {
    data.base64EncodedString().replacingOccurrences(of: "+", with: "-")
      .replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "")
  }

  // MARK: - Keychain

  private static let item: [CFString: Any] = [
    kSecClass: kSecClassGenericPassword, kSecAttrService: "vaultnest.drive.v1",
    kSecAttrAccount: "permission", kSecAttrSynchronizable: false,
  ]

  /// Nil if there is none. Throws if the Keychain can't tell, such as before
  /// the phone was unlocked for the first time.
  private static func permission() throws -> String? {
    var found: CFTypeRef?
    let query = item.merging([kSecReturnData: true]) { $1 }
    switch SecItemCopyMatching(query as CFDictionary, &found) {
    case errSecSuccess: return (found as? Data).map { String(decoding: $0, as: UTF8.self) }
    case errSecItemNotFound: return nil
    default: throw BackupFailure.unavailable
    }
  }

  private static func save(_ permission: String) throws {
    SecItemDelete(item as CFDictionary)
    let new = item.merging([
      kSecValueData: Data(permission.utf8),
      kSecAttrAccessible: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
    ]) { $1 }
    guard SecItemAdd(new as CFDictionary, nil) == errSecSuccess else { throw BackupFailure.failed }
  }

  /// Drops the permission from this phone.
  static func forget() {
    lock.withLock { access = nil }
    SecItemDelete(item as CFDictionary)
  }
}

extension DriveAccess: ASWebAuthenticationPresentationContextProviding {
  func presentationAnchor(for session: ASWebAuthenticationSession) -> ASPresentationAnchor {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    return scenes.flatMap(\.windows).first(where: \.isKeyWindow) ?? ASPresentationAnchor()
  }
}
