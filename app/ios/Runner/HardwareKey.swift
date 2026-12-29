import Foundation
import Security

/// The key that every guess at a PIN, pattern or passphrase needs (threat model
/// R3), what `HardwareKey.kt` is on Android. So copied files can't be guessed at
/// elsewhere.
///
/// The Secure Enclave has no HMAC, only key agreement (ECDH) on P-256. So there
/// are two keys, both made in it, and neither can leave it. What the two agree
/// on is a secret that nobody can compute from their public halves. Apple's key
/// derivation (ANSI X9.63 with SHA-256) mixes the input into it.
///
/// One thing is weaker than on Android: the derivation happens outside the
/// Secure Enclave. Someone who runs code as this app could take the secret with
/// them, instead of having to ask this phone for every guess.
///
/// It needs no passcode, face or finger, since such keys are lost when the user
/// changes those, and with them the PIN. The keys are per app, so they don't
/// show how many vaults there are.
///
/// Rust calls this (app/rust/src/ios.rs), on its own threads. Nothing is logged.
enum HardwareKey {
  /// Must match `KEY_OK` and so on in ios.rs.
  enum Status: Int32 {
    case ok = 0
    case lost = 1
    case unavailable = 2
  }

  private static let own = Data("vaultnest.pin.v1.a".utf8)
  private static let peer = Data("vaultnest.pin.v1.b".utf8)
  /// Keeps what is derived here apart from anything else derived from the keys.
  private static let purpose = Data("vaultnest.pin.v1".utf8)
  private static let lock = NSLock()

  /// Creates the keys if there are none.
  static func ensure() -> Status {
    lock.withLock {
      for tag in [own, peer] {
        switch find(tag) {
        case .success: continue
        // Only if the Keychain says that there is none, not if it can't tell.
        case .failure(.lost): if !create(tag) { return .unavailable }
        case .failure: return .unavailable
        }
      }
      return .ok
    }
  }

  /// Replaces `data`, of `VaultNative.keySize` bytes, with what this phone makes
  /// of it. Never creates a key.
  static func mac(_ data: UnsafeMutableRawBufferPointer) -> Status {
    lock.withLock {
      let key: SecKey
      let other: SecKey
      switch (find(own), find(peer)) {
      case (.success(let a), .success(let b)): (key, other) = (a, b)
      case (.failure(.lost), _), (_, .failure(.lost)): return .lost
      default: return .unavailable
      }
      guard let publicKey = SecKeyCopyPublicKey(other) else { return .unavailable }

      let info = UnsafeMutableRawBufferPointer.allocate(
        byteCount: purpose.count + data.count, alignment: 1)
      defer {
        VaultNative.wipe(info)
        info.deallocate()
      }
      guard let start = info.baseAddress else { return .unavailable }
      info.copyBytes(from: purpose)
      UnsafeMutableRawBufferPointer(rebasing: info[purpose.count...]).copyMemory(
        from: UnsafeRawBufferPointer(data))
      let parameters: [CFString: Any] = [
        SecKeyKeyExchangeParameter.requestedSize.rawValue: data.count,
        // Not a copy, so wiping the buffer wipes this too.
        SecKeyKeyExchangeParameter.sharedInfo.rawValue: Data(
          bytesNoCopy: start, count: info.count, deallocator: .none),
      ]
      // Comes as `Data`, which can't be wiped for sure.
      guard
        let made = SecKeyCopyKeyExchangeResult(
          key, .ecdhKeyExchangeStandardX963SHA256, publicKey, parameters as CFDictionary, nil)
          as Data?, made.count == data.count
      else { return .unavailable }
      data.copyBytes(from: made)
      return .ok
    }
  }

  private enum Missing: Error {
    case lost
    case unavailable
  }

  private static func find(_ tag: Data) -> Result<SecKey, Missing> {
    let query: [CFString: Any] = [
      kSecClass: kSecClassKey,
      kSecAttrKeyClass: kSecAttrKeyClassPrivate,
      kSecAttrApplicationTag: tag,
      kSecReturnRef: true,
    ]
    var found: CFTypeRef?
    switch SecItemCopyMatching(query as CFDictionary, &found) {
    case errSecSuccess:
      guard let found, CFGetTypeID(found) == SecKeyGetTypeID() else {
        return .failure(.unavailable)
      }
      // Checked above; Swift can't cast to this type conditionally.
      return .success(found as! SecKey)
    case errSecItemNotFound: return .failure(.lost)
    default: return .failure(.unavailable)
    }
  }

  private static func create(_ tag: Data) -> Bool {
    guard
      let access = SecAccessControlCreateWithFlags(
        nil, kSecAttrAccessibleWhenUnlockedThisDeviceOnly, .privateKeyUsage, nil)
    else { return false }
    let attributes: [CFString: Any] = [
      kSecAttrKeyType: kSecAttrKeyTypeECSECPrimeRandom,
      kSecAttrKeySizeInBits: 256,
      kSecAttrTokenID: kSecAttrTokenIDSecureEnclave,
      kSecPrivateKeyAttrs: [
        kSecAttrIsPermanent: true,
        kSecAttrApplicationTag: tag,
        kSecAttrAccessControl: access,
      ] as [CFString: Any],
    ]
    return SecKeyCreateRandomKey(attributes as CFDictionary, nil) != nil
  }
}
