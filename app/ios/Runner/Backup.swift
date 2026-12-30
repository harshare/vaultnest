import BackgroundTasks
import Flutter
import Network
import UIKit

/// Backup for `lib/src/features/backup/backup_service.dart`: signing in,
/// uploads, and the downloads of a restore. What `Backup.kt` is on Android.
/// PINs and recovery words go from Dart straight to Rust, never through here.
@MainActor
final class Backup {
  private let channel: FlutterMethodChannel
  private let access = DriveAccess()
  private let worker = DispatchQueue(label: "vaultnest.restore", qos: .userInitiated)

  /// The running download of a restore.
  private var restoring: DriveRemote?

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "vaultberry/backup", binaryMessenger: messenger)
    channel.setMethodCallHandler { [weak self] call, result in self?.handle(call, result) }
    BackupRunner.shared.onProgress = throttled("backupProgress")
    BackupRunner.shared.onFinish = { [weak channel] in
      channel?.invokeMethod("backupFinished", arguments: nil)
    }
  }

  private func handle(_ call: FlutterMethodCall, _ result: @escaping FlutterResult) {
    switch call.method {
    case "isAvailable": result(DriveAccess.isAvailable)
    case "signIn":
      BackupRunner.shared.keepPermission = true
      access.signIn(chooseAccount: call.arguments as? Bool ?? false) { answer in
        switch answer {
        case .success(let allowed): result(allowed)
        case .failure(let reason): result(Self.error(reason))
        }
      }
    case "schedule":
      BackupRunner.shared.schedule(now: call.arguments as? Bool ?? false)
      result(nil)
    case "fetchBackups":
      restore(result) {
        try VaultNative.fetchBackups(root: BackupRunner.root, from: $0)
        return nil
      }
    case "downloadBackup": restore(result) { try VaultNative.downloadBackup(from: $0) }
    case "cancelRestore":
      restoring?.cancel()
      result(nil)
    #if DEBUG
      case "useStandIn":
        FakeDrive.install()
        result(nil)
      case "storedInStandIn": result(FakeDrive.shared.files.map(\.name))
    #endif
    default: result(FlutterMethodNotImplemented)
    }
  }

  private func restore(
    _ result: @escaping FlutterResult, _ step: @escaping (DriveRemote) throws -> Int?
  ) {
    let remote = DriveRemote(
      access, resumeFile: BackupRunner.resumeFile, onProgress: throttled("restoreProgress"))
    restoring = remote
    worker.async {
      let outcome = Result { try step(remote) }
      DispatchQueue.main.async {
        if self.restoring === remote { self.restoring = nil }
        switch outcome {
        case .success(let count): result(count)
        case .failure(let reason): result(Self.error(reason as? BackupFailure ?? .failed))
        }
      }
    }
  }

  private static func error(_ reason: BackupFailure) -> FlutterError {
    FlutterError(code: reason.code, message: nil, details: nil)
  }

  /// At most ten updates a second, and always the last one.
  private func throttled(_ method: String) -> (UInt64, UInt64) -> Void {
    let lock = NSLock()
    var last = Date.distantPast
    return { [weak channel] done, total in
      let due = lock.withLock {
        guard done == total || -last.timeIntervalSinceNow >= 0.1 else { return false }
        last = Date()
        return true
      }
      guard due else { return }
      let share = total > 0 ? Double(done) / Double(total) : 0
      DispatchQueue.main.async { channel?.invokeMethod(method, arguments: share) }
    }
  }
}

/// Uploads backups. The vault can be locked: everything it sends is already
/// encrypted, and Rust sealed the list of it before locking. What
/// `BackupWorker.kt` is on Android.
///
/// iOS has no counterpart to Android's scheduler, so there are two ways:
/// - While the app is open, and for about half a minute after the user left it.
/// - Later in a background task, which iOS starts when it likes, mostly while
///   the phone is charging. It never starts one after the user has closed the
///   app in the app switcher.
@MainActor
final class BackupRunner {
  static let shared = BackupRunner()

  /// Where `main.dart` keeps the vaults.
  nonisolated static let root = support.appendingPathComponent("vaultnest", isDirectory: true).path
  nonisolated static let resumeFile = support.appendingPathComponent("backup_upload")
  nonisolated private static var support: URL {
    FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
  }
  /// Also in Info.plist.
  private static var taskName: String { (Bundle.main.bundleIdentifier ?? "") + ".backup" }

  /// Called on any thread.
  var onProgress: ((UInt64, UInt64) -> Void)?
  var onFinish: (() -> Void)?
  /// The user has just given permission, for a backup that is turned on next or
  /// for a restore. Until the app starts again.
  var keepPermission = false

  private let worker = DispatchQueue(label: "vaultnest.backup", qos: .utility)
  private let network = NWPathMonitor()
  private var path: NWPath?
  private var watching = false
  private var running: DriveRemote?
  /// Asked for while one was running.
  private var again = false
  /// Until there is a network, or the app is open again.
  private var waiting = false
  private var failures = 0

  /// Call it before the app has finished starting.
  func start() {
    BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.taskName, using: .main) { task in
      MainActor.assumeIsolated { self.run(in: task) }
    }
    NotificationCenter.default.addObserver(
      forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
    ) { _ in MainActor.assumeIsolated { self.runIfWaiting() } }
    network.pathUpdateHandler = { path in
      MainActor.assumeIsolated {
        self.path = path
        self.runIfWaiting()
      }
    }
  }

  /// Matches the uploads to the vaults' settings: one a day while any has
  /// backup on, and one at once if there is something to upload, or `now`.
  func schedule(now: Bool) {
    worker.async {
      let needs = VaultNative.backupNeeds(root: Self.root)
      DispatchQueue.main.async {
        guard needs.network != .none else {
          self.waiting = false
          BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.taskName)
          if !self.keepPermission { DriveAccess.forget() }
          return
        }
        self.planTask(soon: now || needs.pending)
        if now || needs.pending {
          self.failures = 0
          self.run()
        }
      }
    }
  }

  private func planTask(soon: Bool) {
    let request = BGProcessingTaskRequest(identifier: Self.taskName)
    request.requiresNetworkConnectivity = true
    if !soon { request.earliestBeginDate = Date().addingTimeInterval(24 * 60 * 60) }
    // Replaces the one that was planned. Fails in the simulator.
    try? BGTaskScheduler.shared.submit(request)
  }

  private func runIfWaiting() {
    if waiting { run() }
  }

  /// Uploads now if it can, or once it can.
  private func run(done: ((Bool) -> Void)? = nil) {
    guard running == nil else {
      again = true
      done?(true)
      return
    }
    watch()
    let background = UIApplication.shared.applicationState == .background
    // A background task has minutes. Otherwise iOS may stop the app any moment.
    let hasTime =
      done != nil || !background || UIApplication.shared.backgroundTimeRemaining > 5
    worker.async {
      let needs = VaultNative.backupNeeds(root: Self.root)
      DispatchQueue.main.async {
        guard needs.network != .none else {
          self.waiting = false
          done?(true)
          return
        }
        let path = self.path
        let metered = path.map { $0.isExpensive || $0.isConstrained } ?? true
        guard self.running == nil, hasTime, path?.status == .satisfied,
          needs.network == .any || !metered
        else {
          self.waiting = true
          done?(false)
          return
        }
        self.waiting = false
        self.upload(metered: metered, done: done)
      }
    }
  }

  private func upload(metered: Bool, done: ((Bool) -> Void)?) {
    let remote = DriveRemote(
      DriveAccess(), resumeFile: Self.resumeFile, onProgress: onProgress ?? { _, _ in })
    running = remote
    var task = UIBackgroundTaskIdentifier.invalid
    let endTask = {
      UIApplication.shared.endBackgroundTask(task)
      task = .invalid
    }
    // iOS closes the app if it doesn't stop in time.
    task = UIApplication.shared.beginBackgroundTask {
      remote.cancel()
      endTask()
    }
    worker.async {
      var failure: BackupFailure?
      do {
        try VaultNative.runBackup(root: Self.root, metered: metered, to: remote)
      } catch { failure = error as? BackupFailure ?? .failed }
      DispatchQueue.main.async {
        self.running = nil
        self.onFinish?()
        self.finished(failure)
        done?(failure != .stopped && failure != .unavailable)
        if task != .invalid { endTask() }
      }
    }
  }

  private func finished(_ failure: BackupFailure?) {
    switch failure {
    case .stopped:
      // Out of time: when the app is open again, or in the background task.
      waiting = true
      planTask(soon: true)
    case .unavailable:
      planTask(soon: true)
      failures += 1
      let delay = 30 * pow(2, Double(min(failures, 6) - 1))
      DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
        if self.failures > 0, self.running == nil { self.run() }
      }
    // Done, or something only the user can solve, which the backup screen
    // shows. The daily run tries again.
    default:
      failures = 0
      planTask(soon: false)
      if again { run() }
    }
    again = false
  }

  private func watch() {
    if !watching { network.start(queue: .main) }
    watching = true
  }

  /// iOS started the app, or woke it up, for a backup.
  private func run(in task: BGTask) {
    planTask(soon: false)
    task.expirationHandler = {
      DispatchQueue.main.async { self.running?.cancel() }
    }
    let start = { self.run { task.setTaskCompleted(success: $0) } }
    if path != nil { return start() }
    // The first answer about the network takes a moment.
    watch()
    DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: start)
  }
}
