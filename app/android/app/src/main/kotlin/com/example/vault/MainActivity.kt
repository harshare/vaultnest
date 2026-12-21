package com.example.vault

import android.os.Bundle
import android.view.WindowManager
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

/**
 * FlutterFragmentActivity (not FlutterActivity) because BiometricPrompt needs
 * a FragmentActivity.
 */
class MainActivity : FlutterFragmentActivity() {
    private lateinit var biometrics: BiometricVault

    override fun onCreate(savedInstanceState: Bundle?) {
        // R5: no screenshots, screen recording or app-switcher previews.
        // Set before super.onCreate so the first frame is already protected.
        window.setFlags(
            WindowManager.LayoutParams.FLAG_SECURE,
            WindowManager.LayoutParams.FLAG_SECURE,
        )
        super.onCreate(savedInstanceState)
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        biometrics = BiometricVault(this)
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, CHANNEL)
            .setMethodCallHandler { call, result ->
                when (call.method) {
                    "isFlagSecure" -> result.success(
                        window.attributes.flags and
                            WindowManager.LayoutParams.FLAG_SECURE != 0,
                    )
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
                    "disable" -> {
                        biometrics.disable()
                        result.success(null)
                    }
                    else -> result.notImplemented()
                }
            }
    }

    private companion object {
        const val CHANNEL = "vaultnest/security"
    }
}
