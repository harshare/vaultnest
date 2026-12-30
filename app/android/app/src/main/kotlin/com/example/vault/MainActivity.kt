package com.example.vault

import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * Hosts the Flutter UI, media import, export and playback ([MediaTransfer],
 * [VaultPlayer]), PDFs ([VaultPdf]), the camera ([VaultCamera]), backup ([Backup]), reminders
 * ([Reminders]), sharing copies ([SafeCopy]), buying Pro ([ProStore]), crash
 * reports ([CrashReports]), and the security channel used by `biometric_unlock.dart` and `keep_awake.dart` in `lib/src/features/security/`.
 *
 * FlutterFragmentActivity (not FlutterActivity) because BiometricPrompt needs
 * a FragmentActivity.
 */
open class MainActivity : FlutterFragmentActivity() {
    private lateinit var biometrics: BiometricVault
    private lateinit var media: MediaTransfer
    private lateinit var player: VaultPlayer
    private lateinit var pdfs: VaultPdf
    private lateinit var camera: VaultCamera
    private lateinit var backup: Backup
    private lateinit var reminders: Reminders
    private lateinit var copies: SafeCopy
    private lateinit var pro: ProStore
    private lateinit var crashes: CrashReports

    override fun onCreate(savedInstanceState: Bundle?) {
        // R5: no screenshots, screen recording or app-switcher previews.
        // Set before super.onCreate so the first frame is already protected.
        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE,
        )
        super.onCreate(savedInstanceState)
    }

    override fun onStop() {
        super.onStop()
        // Before the process may end.
        runCatching { Crashes.collect(this) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        // Before Dart runs and opens the store.
        VaultNative.setHardwareKey(HardwareKey())
        media = MediaTransfer(this, flutterEngine.dartExecutor.binaryMessenger)
        player = VaultPlayer(flutterEngine.dartExecutor.binaryMessenger, flutterEngine.renderer)
        pdfs = VaultPdf(this, flutterEngine.dartExecutor.binaryMessenger)
        camera = VaultCamera(this, flutterEngine.dartExecutor.binaryMessenger, flutterEngine.renderer)
        backup = Backup(this, flutterEngine.dartExecutor.binaryMessenger)
        reminders = Reminders(this, flutterEngine.dartExecutor.binaryMessenger)
        copies = SafeCopy(this, flutterEngine.dartExecutor.binaryMessenger)
        pro = ProStore(this, flutterEngine.dartExecutor.binaryMessenger)
        crashes = CrashReports(this, flutterEngine.dartExecutor.binaryMessenger)
        Expiry.matchDisguise(this)
        biometrics = BiometricVault(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, SECURITY_CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isFlagSecure" -> result.success(
                        window.attributes.flags and
                            WindowManager.LayoutParams.FLAG_SECURE != 0,
                    )
                    // While the user copies the recovery phrase: the screen
                    // turning off would lock the vault.
                    "keepScreenOn" -> {
                        if (call.arguments == true) {
                            window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        } else {
                            window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
                        }
                        result.success(null)
                    }
                    "availability" -> result.success(biometrics.availability())
                    "isEnabled" -> result.success(biometrics.isEnabled())
                    "enable" -> biometrics.enable(
                        call.argument<String>("title").orEmpty(),
                        call.argument<String>("cancel").orEmpty(),
                    ) { result.success(it) }
                    "unlock" -> biometrics.unlock(
                        call.argument<String>("title").orEmpty(),
                        call.argument<String>("cancel").orEmpty(),
                    ) { result.success(it) }
                    "isDisguised" -> result.success(Disguise.isOn(this))
                    "setDisguised" -> {
                        Disguise.set(this, call.arguments == true)
                        result.success(null)
                        // Also takes it off the list of recent apps, where it
                        // would keep the old name.
                        finishAndRemoveTask()
                    }
                    "disable" -> {
                        biometrics.disable()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        media.close()
        player.close()
        pdfs.close()
        camera.dispose()
        backup.close()
        reminders.close()
        copies.close()
        pro.close()
        crashes.close()
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private companion object {
        const val SECURITY_CHANNEL = "vaultberry/security"
    }
}
