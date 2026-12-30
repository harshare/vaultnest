package com.example.vault

import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import androidx.activity.result.IntentSenderRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.fragment.app.FragmentActivity
import com.google.android.gms.auth.api.identity.Identity
import com.google.android.gms.common.api.ApiException
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Executors
import java.util.concurrent.RejectedExecutionException

/**
 * Backup for `lib/src/features/backup/backup_service.dart`: signing in,
 * scheduling [BackupWorker], and the downloads of a restore. PINs and
 * recovery words go from Dart straight to Rust, never through here.
 */
internal class Backup(
    private val activity: FragmentActivity,
    messenger: BinaryMessenger,
) {
    private val channel = MethodChannel(messenger, "vaultberry/backup")
    private val context = activity.applicationContext
    private val main = Handler(Looper.getMainLooper())
    private val worker = Executors.newSingleThreadExecutor()

    /** The call waiting for Google's screen to close. */
    private var waiting: MethodChannel.Result? = null

    /** The running download of a restore. */
    @Volatile private var restoring: DriveRemote? = null

    private val askPermission = activity.registerForActivityResult(
        ActivityResultContracts.StartIntentSenderForResult(),
    ) {
        val granted = try {
            Identity.getAuthorizationClient(activity)
                .getAuthorizationResultFromIntent(it.data).accessToken != null
        } catch (_: ApiException) {
            false
        }
        waiting?.success(granted)
        waiting = null
    }

    init {
        channel.setMethodCallHandler(::handle)
        BackupProgress.listener = throttled("backupProgress")
        BackupProgress.finished = { send("backupFinished", null) }
    }

    fun close() {
        BackupProgress.listener = null
        BackupProgress.finished = null
        restoring?.cancel()
        channel.setMethodCallHandler(null)
        worker.shutdown()
    }

    private fun handle(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "isAvailable" -> result.success(DriveAccess.isAvailable(context))
            "signIn" -> signIn(chooseAccount = call.arguments == true, result)
            "schedule" -> inBackground(result) {
                BackupWorker.schedule(context, now = call.arguments == true)
                null
            }
            "fetchBackups" -> restore(result) {
                -VaultNative.fetchBackups(BackupWorker.root(context).path, it)
            }
            "downloadBackup" -> restore(result, VaultNative::downloadBackup)
            "cancelRestore" -> {
                restoring?.cancel()
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    /** Asks for permission, unless the user gave it before. */
    private fun signIn(chooseAccount: Boolean, result: MethodChannel.Result) {
        if (waiting != null) {
            result.error("failed", null, null)
            return
        }
        waiting = result
        Identity.getAuthorizationClient(activity).authorize(DriveAccess.request(chooseAccount))
            .addOnSuccessListener {
                val screen = it.pendingIntent
                if (it.hasResolution() && screen != null) {
                    askPermission.launch(IntentSenderRequest.Builder(screen.intentSender).build())
                } else {
                    waiting?.success(it.accessToken != null)
                    waiting = null
                }
            }
            .addOnFailureListener {
                // Offline, or this build isn't registered with Google.
                waiting?.error("failed", null, null)
                waiting = null
            }
    }

    /** Runs [step], which returns a count or a negated [BackupStatus]. */
    private fun restore(result: MethodChannel.Result, step: (DriveRemote) -> Int) {
        val remote = DriveRemote(
            DriveAccess(context),
            BackupWorker.resumeFile(context),
            onProgress = throttled("restoreProgress"),
        )
        restoring = remote
        inBackground(result) {
            val outcome = step(remote)
            if (restoring === remote) restoring = null
            outcome
        }
    }

    /** [action] returns the reply; a negative number is a failure. */
    private fun inBackground(result: MethodChannel.Result, action: () -> Int?) {
        try {
            worker.execute {
                val outcome = try {
                    action()
                } catch (_: Exception) {
                    -BackupStatus.FAILED
                }
                main.post {
                    if (outcome != null && outcome < 0) {
                        result.error(code(-outcome), null, null)
                    } else {
                        result.success(outcome)
                    }
                }
            }
        } catch (_: RejectedExecutionException) {
            result.error("stopped", null, null)
        }
    }

    /** At most ten updates a second, and always the last one. */
    private fun throttled(method: String): (Long, Long) -> Unit {
        var last = 0L
        return { done, total ->
            val now = SystemClock.elapsedRealtime()
            if (now - last >= 100 || done == total) {
                last = now
                send(method, if (total > 0) done.toDouble() / total else 0.0)
            }
        }
    }

    private fun send(method: String, argument: Any?) {
        main.post { channel.invokeMethod(method, argument) }
    }

    private fun code(status: Int) = when (status) {
        BackupStatus.UNAVAILABLE -> "unavailable"
        BackupStatus.STOPPED -> "stopped"
        BackupStatus.SIGN_IN -> "signIn"
        BackupStatus.NOT_FOUND -> "notFound"
        else -> "failed"
    }
}
