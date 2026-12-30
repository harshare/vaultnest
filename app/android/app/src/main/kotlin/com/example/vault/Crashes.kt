package com.example.vault

import android.app.Activity
import android.app.ActivityManager
import android.app.Application
import android.app.ApplicationExitInfo
import android.content.Context
import android.content.Intent
import android.content.pm.ApplicationInfo
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

/** Sees to crashes from the start, also when only a [BackupWorker] runs. */
class VaultApplication : Application() {
    override fun onCreate() {
        super.onCreate()
        // Debug builds keep the full text, or nothing could be debugged.
        if (applicationInfo.flags and ApplicationInfo.FLAG_DEBUGGABLE == 0) Crashes.install(this)
    }
}

/**
 * Crash reports for `lib/src/features/crash_reports/`. They are off until the
 * user turns them on, stay on the phone until the user shares them, and say
 * where in the code something went wrong but never what an error said: that
 * can quote a file name or what a document says.
 */
internal object Crashes {
    fun log(context: Context) = CrashLog(File(context.noBackupFilesDir, "crashes"))

    /**
     * Android stores an uncaught exception and may send it to Google, so it
     * gets one without the text. Also if reports are off.
     *
     * The phone's own log still has the text: Android writes that before any
     * handler that an app can set (docs/security-review.md, finding 18).
     */
    fun install(context: Context) {
        val android = Thread.getDefaultUncaughtExceptionHandler()
        Thread.setDefaultUncaughtExceptionHandler { thread, error ->
            runCatching {
                collectPanic(context)
                log(context).add(heading(context), "Kotlin", Crash.describe(error))
            }
            android?.uncaughtException(thread, Crash.of(error))
        }
    }

    /** Takes over what was only noted elsewhere: by Rust, and by Android. */
    fun collect(context: Context) {
        val log = log(context)
        if (!log.isOn) return
        collectPanic(context)
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) return
        val since = log.checkedUntil
        val exits = context.getSystemService(ActivityManager::class.java)
            .getHistoricalProcessExitReasons(null, 0, 0)
            .filter { it.timestamp > since }
            .sortedBy { it.timestamp }
        for (exit in exits) {
            val kind = when (exit.reason) {
                ApplicationExitInfo.REASON_CRASH_NATIVE -> "Native code, signal ${exit.status}"
                ApplicationExitInfo.REASON_ANR -> "The app didn't respond"
                ApplicationExitInfo.REASON_LOW_MEMORY ->
                    if (exit.importance == ActivityManager.RunningAppProcessInfo.IMPORTANCE_FOREGROUND) {
                        "Out of memory"
                    } else {
                        null
                    }
                else -> null // Kotlin's crashes are here already.
            }
            // Never the trace or description, which aren't ours to vouch for.
            if (kind != null) log.add(heading(context, exit.timestamp), kind, "")
        }
        exits.lastOrNull()?.let { log.checkedUntil = it.timestamp }
    }

    private fun collectPanic(context: Context) {
        val panic = VaultNative.takePanic()
        if (panic != 0L) log(context).add(heading(context), "Rust", CrashLog.place(panic))
    }

    /** The version may be newer than the one that crashed. */
    fun heading(context: Context, at: Long = System.currentTimeMillis()): String {
        val app = context.packageManager.getPackageInfo(context.packageName, 0)
        @Suppress("DEPRECATION")
        return CrashLog.heading(app.versionName.orEmpty(), app.versionCode, Build.VERSION.SDK_INT, at)
    }
}

/**
 * The reports on this phone. They aren't encrypted, because crashes happen
 * while the vault is locked, and hold nothing about it. Reports are on while
 * [dir] exists.
 */
internal class CrashLog(private val dir: File) {
    private val checked = File(dir, "checked")

    val isOn get() = dir.isDirectory

    /** Up to when Android's list of ended processes has been read. */
    var checkedUntil: Long
        get() = runCatching { checked.readText().toLong() }.getOrDefault(0)
        set(value) = checked.writeText(value.toString())

    /** Turning them off deletes them. */
    fun set(on: Boolean, now: Long = System.currentTimeMillis()) {
        if (!on) {
            dir.deleteRecursively()
        } else if (!isOn) {
            dir.mkdirs()
            checkedUntil = now
        }
    }

    /** Oldest first. */
    fun reports(): List<String> = files().map { it.readText() }

    fun clear() = files().forEach { it.delete() }

    /** Does nothing while reports are off. Twice the same is kept once. */
    @Synchronized
    fun add(heading: String, kind: String, details: String) {
        if (!isOn) return
        val report = "$heading\n$kind\n$details".trimEnd().take(MAX_LENGTH)
        val files = files()
        if (files.any { it.readText() == report }) return
        files.dropLast(MAX_REPORTS - 1).forEach { it.delete() }
        val number = files.lastOrNull()?.name?.toInt() ?: 0
        File(dir, "${number + 1}").writeText(report)
    }

    private fun files() = dir.listFiles().orEmpty()
        .filter { it.name.toIntOrNull() != null }
        .sortedBy { it.name.toInt() }

    companion object {
        const val MAX_REPORTS = 10
        const val MAX_LENGTH = 8_000

        /** Only the day: the time could be matched with what someone did. */
        fun heading(version: String, build: Int, sdk: Int, at: Long, zone: TimeZone = TimeZone.getDefault()): String {
            val day = SimpleDateFormat("yyyy-MM-dd", Locale.ROOT).apply { timeZone = zone }.format(Date(at))
            return "$day, version $version ($build), Android API $sdk"
        }

        /** For `app/tool/find_panic.dart`. See `app/rust/src/panics.rs`. */
        fun place(panic: Long) =
            "%08x:%d".format(Locale.ROOT, panic ushr 32, panic and 0xffffffff)
    }
}

/** An exception without its text: only its type and where it was thrown. */
internal class Crash private constructor(private val name: String, cause: Crash?) :
    Throwable(null, cause) {
    override fun toString() = name

    companion object {
        private const val MAX_CAUSES = 4

        fun of(error: Throwable, depth: Int = 0): Crash {
            val cause = error.cause?.takeIf { it !== error && depth < MAX_CAUSES }
            return Crash(error.javaClass.name, cause?.let { of(it, depth + 1) })
                .apply { stackTrace = error.stackTrace }
        }

        fun describe(error: Throwable): String = buildString {
            var next: Throwable? = of(error)
            while (next != null) {
                appendLine(next)
                next.stackTrace.take(30).forEach { appendLine("  at $it") }
                next = next.cause
            }
        }
    }
}

/** The channel to `crash_reports.dart`. */
internal class CrashReports(private val activity: Activity, messenger: BinaryMessenger) {
    private val channel = MethodChannel(messenger, "vaultberry/crashes")
    private val log = Crashes.log(activity)

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "isOn" -> result.success(log.isOn)
                "set" -> {
                    log.set(call.arguments == true)
                    result.success(null)
                }
                "reports" -> {
                    Crashes.collect(activity)
                    result.success(log.reports())
                }
                "clear" -> {
                    log.clear()
                    result.success(null)
                }
                "record" -> {
                    // Already without the error's text.
                    log.add(Crashes.heading(activity), "Dart", call.arguments as String)
                    result.success(null)
                }
                "share" -> {
                    share(log.reports().joinToString("\n\n"))
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun close() = channel.setMethodCallHandler(null)

    /** As text in the request itself, so there is no file. */
    private fun share(text: String) {
        val send = Intent(Intent.ACTION_SEND).setType("text/plain").putExtra(Intent.EXTRA_TEXT, text)
        activity.startActivity(Intent.createChooser(send, null))
    }
}
