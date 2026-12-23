package com.example.vault

import android.content.Context
import android.net.ConnectivityManager
import android.os.SystemClock
import androidx.work.Constraints
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.ExistingWorkPolicy
import androidx.work.NetworkType
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkInfo
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Uploads backups in the background. The vault can be locked: everything it
 * sends is already encrypted, and Rust sealed the list of it before locking.
 */
class BackupWorker(context: Context, parameters: WorkerParameters) :
    Worker(context, parameters) {
    @Volatile private var remote: DriveRemote? = null

    override fun doWork(): Result {
        val started = SystemClock.elapsedRealtime()
        // Android stops a worker after 10 minutes. Stop a little earlier, so
        // that the rest can be scheduled without the growing delay that
        // follows a failure.
        val outOfTime = { SystemClock.elapsedRealtime() - started > MAX_RUN_MS }
        val drive = DriveRemote(
            DriveAccess(applicationContext),
            resumeFile(applicationContext),
            onProgress = BackupProgress::report,
            stop = { isStopped || outOfTime() },
        )
        remote = drive
        val status = try {
            VaultNative.runBackup(root(applicationContext).path, isMetered(), drive)
        } finally {
            remote = null
            BackupProgress.finish()
        }
        return when {
            status == BackupStatus.STOPPED && !isStopped -> {
                enqueue(applicationContext)
                Result.success()
            }
            status == BackupStatus.UNAVAILABLE || status == BackupStatus.STOPPED ->
                Result.retry()
            // Done, or something only the user can solve, which the backup
            // screen shows. The daily run tries again.
            else -> Result.success()
        }
    }

    override fun onStopped() {
        remote?.cancel()
    }

    private fun isMetered() =
        applicationContext.getSystemService(ConnectivityManager::class.java)
            .isActiveNetworkMetered

    companion object {
        private const val DAILY = "backup-daily"
        private const val ONCE = "backup"
        private const val MAX_RUN_MS = 9 * 60 * 1000L

        /** Where `main.dart` keeps the vaults. */
        fun root(context: Context) = File(context.filesDir, "vaultnest")

        fun resumeFile(context: Context) = File(context.noBackupFilesDir, "backup_upload")

        /**
         * Matches the schedule to the vaults' settings: a daily run while any
         * has backup on, and one as soon as possible if there is something to
         * upload, or [now]. Blocks; not for the main thread.
         */
        fun schedule(context: Context, now: Boolean) {
            val work = WorkManager.getInstance(context)
            val needs = VaultNative.backupNeeds(root(context).path)
            val constraints = constraints(needs)
            if (constraints == null) {
                work.cancelUniqueWork(DAILY)
                work.cancelUniqueWork(ONCE)
                return
            }
            work.enqueueUniquePeriodicWork(
                DAILY,
                ExistingPeriodicWorkPolicy.UPDATE,
                PeriodicWorkRequestBuilder<BackupWorker>(1, TimeUnit.DAYS)
                    .setConstraints(constraints)
                    .build(),
            )
            if (now || needs and VaultNative.BACKUP_PENDING != 0) enqueue(context)
        }

        private fun enqueue(context: Context) {
            val constraints =
                constraints(VaultNative.backupNeeds(root(context).path)) ?: return
            val work = WorkManager.getInstance(context)
            // A running upload carries on, and this one follows. One that only
            // waits is replaced, since the settings may have changed.
            val running = work.getWorkInfosForUniqueWork(ONCE).get()
                .any { it.state == WorkInfo.State.RUNNING }
            work.enqueueUniqueWork(
                ONCE,
                if (running) {
                    ExistingWorkPolicy.APPEND_OR_REPLACE
                } else {
                    ExistingWorkPolicy.REPLACE
                },
                OneTimeWorkRequestBuilder<BackupWorker>().setConstraints(constraints).build(),
            )
        }

        private fun constraints(needs: Int): Constraints? {
            val network = when (needs and VaultNative.BACKUP_PENDING.inv()) {
                VaultNative.BACKUP_WIFI -> NetworkType.UNMETERED
                VaultNative.BACKUP_NETWORK -> NetworkType.CONNECTED
                else -> return null
            }
            return Constraints.Builder().setRequiredNetworkType(network).build()
        }
    }
}

/** Tells the backup screen, if it is open, how far a running backup is. */
internal object BackupProgress {
    @Volatile var listener: ((done: Long, total: Long) -> Unit)? = null

    @Volatile var finished: (() -> Unit)? = null

    fun report(done: Long, total: Long) {
        listener?.invoke(done, total)
    }

    fun finish() {
        finished?.invoke()
    }
}
