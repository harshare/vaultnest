import Flutter
import UIKit
import UniformTypeIdentifiers

/// Shares the copy of a document that `lib/src/features/safe_copy/` made,
/// through the share sheet. What `SafeCopy.kt` is on Android.
///
/// This app never writes the copy to a file. Rust holds it in memory, also
/// after the vault has locked, and it is read from there once the user chose
/// where it goes.
///
/// Must be used on the main thread.
final class SafeCopy {
  private let channel: FlutterMethodChannel
  private let worker = DispatchQueue(label: "vaultnest.share", qos: .userInitiated)

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vaultberry/share", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in
      let arguments = call.arguments as? [String: Any]
      guard let self, call.method == "share",
        let copy = (arguments?["copy"] as? NSNumber)?.uint32Value
      else { return result(FlutterMethodNotImplemented) }
      let pdf = arguments?["pdf"] as? Bool ?? true
      self.worker.async {
        let shared = SharedCopy(copy, pdf: pdf)
        DispatchQueue.main.async {
          let shown = shared.map(self.show) ?? false
          result(shown ? nil : FlutterError(code: "failed", message: nil, details: nil))
        }
      }
    }
  }

  private func show(_ copy: SharedCopy) -> Bool {
    let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
    var top = scenes.flatMap(\.windows).first(where: \.isKeyWindow)?.rootViewController
    while let next = top?.presentedViewController { top = next }
    guard let top else {
      copy.withdraw()
      return false
    }
    let items = UIActivityItemsConfiguration(itemProviders: [copy.provider()])
    items.metadataProvider = { $0 == .title ? "Document" : nil }
    let sheet = UIActivityViewController(activityItemsConfiguration: items)
    sheet.completionWithItemsHandler = { activity, _, _, _ in
      // Closed without choosing. Otherwise an app may still read it.
      if activity == nil { copy.withdraw() }
    }
    // An iPad shows it as a popover, which needs a place.
    sheet.popoverPresentationController?.sourceView = top.view
    sheet.popoverPresentationController?.sourceRect = CGRect(
      x: top.view.bounds.midX, y: top.view.bounds.maxY, width: 0, height: 0)
    top.present(sheet, animated: true)
    return true
  }
}

/// The file that was shared last. It outlives the lock that comes with leaving
/// the app. It is wiped `lifetime` after it was last read, when another one is
/// shared, or with the process.
private final class SharedCopy {
  private static let lifetime: TimeInterval = 10 * 60

  private let token = Int64.random(in: .min ... .max)
  private let size: Int
  private let type: UTType
  private let lock = NSLock()
  private var usedAt = SharedCopy.clock()

  /// Nil if the copy is gone.
  init?(_ copy: UInt32, pdf: Bool) {
    guard let size = try? VaultNative.shareCopy(copy, token: token, pdf: pdf) else { return nil }
    self.size = size
    type = pdf ? .pdf : .jpeg
    withdrawLater()
  }

  func provider() -> NSItemProvider {
    let provider = NSItemProvider()
    // Says nothing about the document. iOS adds the ending.
    provider.suggestedName = "Document"
    provider.registerDataRepresentation(forTypeIdentifier: type.identifier, visibility: .all) {
      answer in
      let content = self.read()
      answer(content, content == nil ? CocoaError(.fileReadUnknown) : nil)
      return nil
    }
    return provider
  }

  func withdraw() { VaultNative.withdrawCopy(token: token) }

  private func read() -> Data? {
    // iOS may have stopped the clock for the timer below.
    guard remaining > 0 else {
      withdraw()
      return nil
    }
    lock.withLock { usedAt = Self.clock() }
    return try? VaultNative.readShared(token: token, size: size)
  }

  private var remaining: TimeInterval { lock.withLock { usedAt } + Self.lifetime - Self.clock() }

  private func withdrawLater() {
    DispatchQueue.main.asyncAfter(wallDeadline: .now() + max(remaining, 1)) {
      if self.remaining > 0 { self.withdrawLater() } else { self.withdraw() }
    }
  }

  /// Seconds that also pass while the phone sleeps, and that the user can't set.
  private static func clock() -> TimeInterval {
    TimeInterval(clock_gettime_nsec_np(CLOCK_MONOTONIC)) / 1e9
  }
}
