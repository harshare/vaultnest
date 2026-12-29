import Flutter
import UIKit

/// Hosts the Flutter UI, media import, export and playback (`MediaTransfer`,
/// `VaultPlayer`), and the security channel used by `keep_awake.dart`. Android
/// has more channels; the app hides what isn't here.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var media: MediaTransfer?
  private var player: VaultPlayer?
  private var security: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    MediaTransfer.removeLeftovers()
    keepVaultsOutOfBackups()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.applicationRegistrar
    media = MediaTransfer(messenger: registrar.messenger())
    player = VaultPlayer(messenger: registrar.messenger(), textures: registrar.textures())
    let security = FlutterMethodChannel(
      name: "vaultnest/security", binaryMessenger: registrar.messenger())
    security.setMethodCallHandler { call, result in
      switch call.method {
      // While the user copies the recovery phrase: the screen turning off
      // would lock the vault.
      case "keepScreenOn":
        UIApplication.shared.isIdleTimerDisabled = call.arguments as? Bool ?? false
        result(nil)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    self.security = security
  }

  /// iCloud and computer backups would show that there are vaults, and how
  /// large they are. The directory is the one that main.dart uses.
  private func keepVaultsOutOfBackups() {
    let files = FileManager.default
    guard
      var directory = try? files.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      ).appendingPathComponent("vaultnest", isDirectory: true)
    else { return }
    try? files.createDirectory(at: directory, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? directory.setResourceValues(values)
  }
}
