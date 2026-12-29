import Foundation
import Photos

/// The original file of an item in the photo library, read part by part.
///
/// Photos hands out the parts as fast as it can, so its queue is held up until
/// the last one was used. A long video never has to fit in memory, and is
/// never copied to a file.
final class LibraryStream {
  private let condition = NSCondition()
  private var part = Data()
  private var finished = false
  private var failed = false
  private var stopped = false
  private var request = PHInvalidAssetResourceDataRequestID

  init(_ resource: PHAssetResource) {
    let options = PHAssetResourceRequestOptions()
    // The original may only be in the user's own iCloud. iOS fetches it.
    options.isNetworkAccessAllowed = true
    request = PHAssetResourceManager.default().requestData(
      for: resource, options: options,
      dataReceivedHandler: { [weak self] in self?.receive($0) },
      completionHandler: { [weak self] in self?.finish(failed: $0 != nil) })
  }

  /// Must be called when done, also after a failure.
  func close() {
    condition.lock()
    stopped = true
    part = Data()
    condition.broadcast()
    condition.unlock()
    PHAssetResourceManager.default().cancelDataRequest(request)
  }

  /// Fills the start of `buffer`. Returns 0 at the end. `isCancelled` is asked
  /// while waiting too: iCloud can take long.
  func read(into buffer: UnsafeMutableRawBufferPointer, isCancelled: () -> Bool) throws -> Int {
    condition.lock()
    defer { condition.unlock() }
    while part.isEmpty && !finished {
      if isCancelled() { throw CocoaError(.userCancelled) }
      _ = condition.wait(until: Date(timeIntervalSinceNow: 0.2))
    }
    if part.isEmpty {
      if failed { throw CocoaError(.fileReadUnknown) }
      return 0
    }
    let count = min(part.count, buffer.count)
    part.copyBytes(to: buffer, count: count)
    part = part.count == count ? Data() : part.dropFirst(count)
    if part.isEmpty { condition.broadcast() }
    return count
  }

  private func receive(_ data: Data) {
    condition.lock()
    defer { condition.unlock() }
    while !part.isEmpty && !stopped { condition.wait() }
    if !stopped { part = data }
  }

  private func finish(failed: Bool) {
    condition.lock()
    finished = true
    self.failed = failed
    condition.broadcast()
    condition.unlock()
  }
}
