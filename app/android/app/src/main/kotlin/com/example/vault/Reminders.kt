package com.example.vault

import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.FragmentActivity
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/** [Expiry] for `lib/src/features/reminders/reminder_service.dart`. */
internal class Reminders(
    private val activity: FragmentActivity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "vaultnest/reminders")
    private val context = activity.applicationContext
    private val main = Handler(Looper.getMainLooper())

    /** One at a time, so that the last call wins. */
    private val worker = Executors.newSingleThreadExecutor()

    private var asking: MethodChannel.Result? = null
    private val askPermission = activity.registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) {
        asking?.success(Expiry.isAllowed(context))
        asking = null
    }

    init {
        channel.setMethodCallHandler(::handle)
    }

    fun close() {
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAllowed" -> result.success(Expiry.isAllowed(context))
            "request" -> request(result)
            "openSettings" -> {
                activity.startActivity(settings())
                result.success(null)
            }
            "update" -> {
                val daysBefore = call.argument<List<Int>>("daysBefore").orEmpty()
                val widget = call.argument<String>("widget")
                // Small numbers arrive as Int, large ones as Long.
                val days = call.argument<List<Number>>("days").orEmpty()
                val names = call.argument<List<String>>("names")
                inBackground(result) {
                    Expiry.update(
                        context,
                        daysBefore,
                        WidgetMode.entries.find { it.name == widget } ?: WidgetMode.off,
                        days.mapIndexed { i, day ->
                            ExpiringDocument(day.toLong(), names?.getOrNull(i))
                        },
                    )
                }
            }
            "clear" -> inBackground(result) { Expiry.clear(context) }
            else -> result.notImplemented()
        }
    }

    private fun request(result: MethodChannel.Result) {
        when {
            Expiry.isAllowed(context) -> result.success(true)
            // Before Android 13 there is nothing to ask.
            Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU -> result.success(false)
            asking != null -> result.error("busy", null, null)
            else -> {
                asking = result
                askPermission.launch(Expiry.PERMISSION)
            }
        }
    }

    private fun settings() = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
        Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS)
            .putExtra(Settings.EXTRA_APP_PACKAGE, context.packageName)
    } else {
        Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", context.packageName, null),
        )
    }

    private fun inBackground(result: MethodChannel.Result, action: () -> Unit) {
        try {
            worker.execute {
                val worked = try {
                    action()
                    true
                } catch (_: Exception) {
                    false
                }
                main.post {
                    if (worked) result.success(null) else result.error("failed", null, null)
                }
            }
        } catch (_: RejectedExecutionException) {
            result.error("failed", null, null)
        }
    }
}
