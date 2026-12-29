import Foundation
import LocalAuthentication
import Security

/// Opt-in biometric unlock (threat model R4), what `BiometricVault.kt` is on
/// Android.
///
/// A random 32-byte platform key is kept in the Keychain. iOS releases it only
/// - after Face ID or Touch ID, never for the phone's passcode;
/// - on this device, while it is unlocked and has a passcode;
/// - until a face or finger is added or removed, which makes it unreadable.
///
/// It goes straight to Rust (`VaultNative`). Biometrics are never the only
/// factor: the core refuses to enrol a key without the vault's secret.
///
/// Results are plain status strings; nothing secret or identifying is returned
/// or logged. `done` is called on the main thread.
final class BiometricVault {
  private static let service = "vaultnest.platform.v1"
  private static let keyAccount = "key"
  /// Says that there was a key, once iOS made it unreadable. Holds nothing.
  private static let markerAccount = "enabled"

  private let worker = DispatchQueue(label: "vaultnest.biometrics", qos: .userInitiated)

  /// "available", "none-enrolled" or "unavailable".
  func availability() -> String {
    var error: NSError?
    if LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &error) {
      return "available"
    }
    switch error.map({ LAError.Code(rawValue: $0.code) }) {
    // Too many wrong tries. The prompt says so.
    case .biometryLockout: return "available"
    case .biometryNotEnrolled, .passcodeNotSet: return "none-enrolled"
    default: return "unavailable"
    }
  }

  func isEnabled() -> Bool {
    var query = Self.query(Self.markerAccount)
    query[kSecReturnAttributes] = true
    return SecItemCopyMatching(query as CFDictionary, nil) == errSecSuccess
  }

  /// Enrols biometric unlock for the open vault. "ok", "cancelled", "lockout",
  /// "locked", "unavailable" or "failed".
  func enable(title: String, cancel: String, done: @escaping (String) -> Void) {
    guard availability() == "available" else { return done("unavailable") }
    Self.forget()
    guard let access = Self.access() else { return done("failed") }
    let context = Self.context(cancel)
    Self.ask(context, access, .createItem, title) { allowed, error in
      self.worker.async {
        let status = allowed ? Self.enroll(access, context) : Self.status(of: error)
        if status != "ok" { Self.forget() }
        DispatchQueue.main.async { done(status) }
      }
    }
  }

  /// Unlocks the vault that has the key. "ok", "cancelled", "lockout",
  /// "invalidated" (faces or fingers changed, so this was turned off),
  /// "not-enabled" or "failed".
  func unlock(title: String, cancel: String, done: @escaping (String) -> Void) {
    guard isEnabled() else { return done("not-enabled") }
    guard let access = Self.access() else { return done("failed") }
    let context = Self.context(cancel)
    Self.ask(context, access, .useItem, title) { allowed, error in
      self.worker.async {
        let status = allowed ? Self.unlock(context) : Self.status(of: error)
        if status == "invalidated" { Self.forget() }
        DispatchQueue.main.async { done(status) }
      }
    }
  }

  /// Deletes the key. Also needed when the app is installed: the Keychain
  /// outlives an app that is deleted.
  static func forget() {
    let all = [kSecClass: kSecClassGenericPassword, kSecAttrService: service] as [CFString: Any]
    SecItemDelete(all as CFDictionary)
  }

  // MARK: - The key

  private static func enroll(_ access: SecAccessControl, _ context: LAContext) -> String {
    let key = UnsafeMutableRawBufferPointer.allocate(
      byteCount: VaultNative.keySize, alignment: 1)
    defer {
      VaultNative.wipe(key)
      key.deallocate()
    }
    guard let start = key.baseAddress,
      SecRandomCopyBytes(kSecRandomDefault, key.count, start) == errSecSuccess
    else { return "failed" }

    var item = query(keyAccount)
    item[kSecAttrAccessControl] = access
    item[kSecUseAuthenticationContext] = context
    // Not a copy, so wiping the buffer wipes this too.
    item[kSecValueData] = Data(bytesNoCopy: start, count: key.count, deallocator: .none)
    guard SecItemAdd(item as CFDictionary, nil) == errSecSuccess else { return "failed" }

    do {
      try VaultNative.enrollPlatformKey(UnsafeRawBufferPointer(key))
    } catch {
      return error as? VaultNative.Failure == .locked ? "locked" : "failed"
    }
    var marker = query(markerAccount)
    marker[kSecAttrAccessible] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
    marker[kSecValueData] = Data()
    return SecItemAdd(marker as CFDictionary, nil) == errSecSuccess ? "ok" : "failed"
  }

  private static func unlock(_ context: LAContext) -> String {
    var item = query(keyAccount)
    item[kSecUseAuthenticationContext] = context
    item[kSecReturnData] = true
    var found: CFTypeRef?
    switch SecItemCopyMatching(item as CFDictionary, &found) {
    case errSecSuccess: break
    case errSecItemNotFound: return "invalidated"
    case errSecUserCanceled: return "cancelled"
    default: return "failed"
    }
    // The Keychain only gives out keys as `Data`, which can't be wiped.
    guard let key = found as? Data, key.count == VaultNative.keySize else { return "failed" }
    do {
      try key.withUnsafeBytes(VaultNative.unlock)
      return "ok"
    } catch {
      return "failed"
    }
  }

  private static func query(_ account: String) -> [CFString: Any] {
    [
      kSecClass: kSecClassGenericPassword,
      kSecAttrService: service,
      kSecAttrAccount: account,
      kSecAttrSynchronizable: false,
    ]
  }

  // The simulator has no passcode and can't ask for an access control, so there
  // the key is NOT protected. That build only shows that the steps fit together;
  // the protection has to be tried on an iPhone.
  #if targetEnvironment(simulator)
    private static func access() -> SecAccessControl? {
      SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, [], nil)
    }

    private static func ask(
      _ context: LAContext, _ access: SecAccessControl, _ operation: LAAccessControlOperation,
      _ reason: String, _ reply: @escaping (Bool, Error?) -> Void
    ) {
      context.evaluatePolicy(
        .deviceOwnerAuthenticationWithBiometrics, localizedReason: reason, reply: reply)
    }
  #else
    private static func access() -> SecAccessControl? {
      SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenPasscodeSetThisDeviceOnly, .biometryCurrentSet, nil)
    }

    private static func ask(
      _ context: LAContext, _ access: SecAccessControl, _ operation: LAAccessControlOperation,
      _ reason: String, _ reply: @escaping (Bool, Error?) -> Void
    ) {
      context.evaluateAccessControl(
        access, operation: operation, localizedReason: reason, reply: reply)
    }
  #endif

  private static func context(_ cancel: String) -> LAContext {
    let context = LAContext()
    context.localizedCancelTitle = cancel
    context.localizedFallbackTitle = ""  // no "Enter Password"
    return context
  }

  private static func status(of error: Error?) -> String {
    switch (error as? LAError)?.code {
    case .userCancel, .appCancel, .systemCancel, .userFallback: return "cancelled"
    case .biometryLockout: return "lockout"
    case .biometryNotAvailable, .biometryNotEnrolled, .passcodeNotSet: return "unavailable"
    default: return "failed"
    }
  }
}
