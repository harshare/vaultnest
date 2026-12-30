import Flutter
import UIKit

/// Hosts the Flutter UI, media import, export and playback (`MediaTransfer`,
/// `VaultPlayer`), PDFs (`VaultPdf`), the camera (`VaultCamera`), sharing (`SafeCopy`), buying Pro
/// (`ProStore`), `Reminders`, `Backup`, and the security channel used by
/// `biometric_unlock.dart` and `keep_awake.dart`. Android has more channels;
/// the app hides what isn't here.
@main
@objc class AppDelegate: FlutterAppDelegate, FlutterImplicitEngineDelegate {
  private var media: MediaTransfer?
  private var player: VaultPlayer?
  private var pdf: VaultPdf?
  private var camera: VaultCamera?
  private var safeCopy: SafeCopy?
  private var pro: ProStore?
  private var reminders: Reminders?
  private var backup: Backup?
  private let biometrics = BiometricVault()
  private var security: FlutterMethodChannel?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    MediaTransfer.removeLeftovers()
    prepareVaults()
    VaultNative.useHardwareKey()
    BackupRunner.shared.start()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  func didInitializeImplicitFlutterEngine(_ engineBridge: FlutterImplicitEngineBridge) {
    GeneratedPluginRegistrant.register(with: engineBridge.pluginRegistry)
    let registrar = engineBridge.applicationRegistrar
    media = MediaTransfer(messenger: registrar.messenger())
    player = VaultPlayer(messenger: registrar.messenger(), textures: registrar.textures())
    pdf = VaultPdf(messenger: registrar.messenger())
    camera = VaultCamera(messenger: registrar.messenger(), textures: registrar.textures())
    safeCopy = SafeCopy(messenger: registrar.messenger())
    pro = ProStore(messenger: registrar.messenger())
    reminders = Reminders(messenger: registrar.messenger())
    backup = Backup(messenger: registrar.messenger())
    let security = FlutterMethodChannel(
      name: "vaultberry/security", binaryMessenger: registrar.messenger())
    security.setMethodCallHandler { [biometrics] call, result in
      let arguments = call.arguments as? [String: Any]
      let title = arguments?["title"] as? String ?? ""
      let cancel = arguments?["cancel"] as? String ?? ""
      switch call.method {
      case "availability": result(biometrics.availability())
      case "isEnabled": result(biometrics.isEnabled())
      case "enable": biometrics.enable(title: title, cancel: cancel) { result($0) }
      case "unlock": biometrics.unlock(title: title, cancel: cancel) { result($0) }
      case "disable":
        BiometricVault.forget()
        result(nil)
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
  ///
  /// If there is none, the app was just installed. A key in the Keychain is
  /// then from an earlier installation.
  private func prepareVaults() {
    let files = FileManager.default
    guard
      var directory = try? files.url(
        for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true
      ).appendingPathComponent("vaultnest", isDirectory: true)
    else { return }
    if !files.fileExists(atPath: directory.path) {
      BiometricVault.forget()
      DriveAccess.forget()
    }
    try? files.createDirectory(at: directory, withIntermediateDirectories: true)
    var values = URLResourceValues()
    values.isExcludedFromBackup = true
    try? directory.setResourceValues(values)
  }
}
