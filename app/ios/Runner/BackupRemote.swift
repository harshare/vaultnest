import Foundation

/// Backup storage as Rust sees it (app/rust/src/ios.rs). It handles only
/// encrypted files and random names, and is called from one thread at a time.
protocol BackupRemote: AnyObject {
  /// Every file that is stored.
  func list() throws -> [StoredFile]
  func upload(name: String, path: String) throws
  /// Fails if the file is longer than `max` bytes.
  func download(id: String, path: String, max: UInt64) throws
  func delete(id: String) throws
  /// Bytes done before the next file, and in total.
  func progress(done: UInt64, total: UInt64)
  var isCancelled: Bool { get }
}

struct StoredFile: Equatable {
  var id: String
  var name: String
  var size: UInt64
}

/// Why it failed. Must match platform.rs.
enum BackupFailure: Int32, Error {
  /// No connection or a temporary failure: try again later.
  case unavailable = 1
  case stopped = 2
  case signIn = 3
  case full = 4
  case failed = 5
  case notFound = 6

  /// For `backup_service.dart`.
  var code: String {
    switch self {
    case .unavailable: "unavailable"
    case .stopped: "stopped"
    case .signIn: "signIn"
    case .notFound: "notFound"
    case .full, .failed: "failed"
    }
  }
}
