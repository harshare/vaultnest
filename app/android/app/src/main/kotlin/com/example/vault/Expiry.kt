package com.example.vault

import android.Manifest
import android.annotation.SuppressLint
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.os.Build
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.work.ExistingPeriodicWorkPolicy
import androidx.work.PeriodicWorkRequestBuilder
import androidx.work.WorkManager
import androidx.work.Worker
import androidx.work.WorkerParameters
import java.util.TimeZone
import java.util.concurrent.TimeUnit

/**
 * Reminders and the widget for documents that expire, while the vault is
 * locked. `reminders.dart` hands over the plan whenever a vault is open.
 *
 * Android is only ever asked to run [ExpiryWorker] once a day, so neither its
 * list of alarms nor WorkManager's database says when something expires.
 * WorkManager keeps that going after a restart of the phone.
 *
 * While the app is disguised there are no notifications and no widget: Android
 * shows both with the app's real name.
 *
 * Blocks; not for the main thread, except [matchDisguise].
 */
internal object Expiry {
    private const val WORK = "expiry"
    private const val CHANNEL = "expiry"

    /** Replaces what is planned. */
    @Synchronized
    fun update(
        context: Context,
        daysBefore: List<Int>,
        widget: WidgetMode,
        documents: List<ExpiringDocument>,
    ) {
        val file = ExpiryFile.of(context)
        val plan = ExpiryPlan.make(daysBefore, widget, documents, file.read(), today())
        file.write(plan)
        if (daysBefore.isEmpty()) NotificationManagerCompat.from(context).cancelAll()
        ExpiryWidgetProvider.refresh(context)
        schedule(context, plan)
    }

    /** Forgets it all, and takes back what is on the screen. */
    @Synchronized
    fun clear(context: Context) {
        ExpiryFile.of(context).delete()
        NotificationManagerCompat.from(context).cancelAll()
        ExpiryWidgetProvider.refresh(context)
        WorkManager.getInstance(context).cancelUniqueWork(WORK)
    }

    /** The daily look at the plan. */
    @Synchronized
    fun check(context: Context) {
        val file = ExpiryFile.of(context)
        if (!file.exists()) return
        val plan = file.read()
        if (plan != null) {
            val today = today()
            // First, so that a crash can't repeat a reminder every day.
            val checked = plan.copy(checkedDay = today)
            file.write(checked)
            if (!Disguise.isOn(context)) plan.due(today).forEach { notify(context, it) }
            schedule(context, checked)
        }
        ExpiryWidgetProvider.refresh(context)
    }

    /** Whether the user lets the app show reminders. */
    fun isAllowed(context: Context): Boolean {
        val manager = NotificationManagerCompat.from(context)
        return manager.areNotificationsEnabled() &&
            manager.getNotificationChannel(CHANNEL)?.importance !=
            NotificationManager.IMPORTANCE_NONE
    }

    /** Hides what would show the app's name, or allows it again. */
    fun matchDisguise(context: Context) {
        val disguised = Disguise.isOn(context)
        if (disguised) NotificationManagerCompat.from(context).cancelAll()
        ExpiryWidgetProvider.setAvailable(context, !disguised)
    }

    private fun today() = ExpiryPlan.localDay(System.currentTimeMillis(), TimeZone.getDefault())

    private fun schedule(context: Context, plan: ExpiryPlan) {
        WorkManager.getInstance(context).enqueueUniquePeriodicWork(
            WORK,
            // Doesn't stop the worker if this is called from it.
            ExistingPeriodicWorkPolicy.UPDATE,
            PeriodicWorkRequestBuilder<ExpiryWorker>(1, TimeUnit.DAYS)
                // Only for the next run. Each run sets it again, or the time of
                // day would drift.
                .setNextScheduleTimeOverride(
                    plan.nextCheck(System.currentTimeMillis(), TimeZone.getDefault()),
                )
                .build(),
        )
    }

    /** Never says which document, or even what kind: anyone may see it. */
    @SuppressLint("MissingPermission") // isAllowed
    private fun notify(context: Context, reminder: Reminder) {
        if (!isAllowed(context)) return
        val manager = NotificationManagerCompat.from(context)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            manager.createNotificationChannel(
                NotificationChannel(
                    CHANNEL,
                    context.getString(R.string.reminders),
                    NotificationManager.IMPORTANCE_DEFAULT,
                ),
            )
        }
        manager.notify(
            // A later reminder for the same day replaces this one.
            (reminder.day % Int.MAX_VALUE).toInt(),
            NotificationCompat.Builder(context, CHANNEL)
                .setSmallIcon(R.drawable.ic_reminder)
                .setContentTitle(text(context, reminder))
                .setContentText(context.getString(R.string.reminder_open))
                .setCategory(NotificationCompat.CATEGORY_REMINDER)
                .setContentIntent(openApp(context))
                .setAutoCancel(true)
                .build(),
        )
    }

    private fun text(context: Context, reminder: Reminder): String = when (reminder.daysLeft) {
        0 -> context.resources.getQuantityString(
            R.plurals.expires_today, reminder.count, reminder.count,
        )
        1 -> context.resources.getQuantityString(
            R.plurals.expires_tomorrow, reminder.count, reminder.count,
        )
        else -> context.resources.getQuantityString(
            R.plurals.expires_in_days, reminder.count, reminder.count, reminder.daysLeft,
        )
    }

    /** Opens the app as its icon does: at the unlock screen. */
    fun openApp(context: Context): PendingIntent? =
        context.packageManager.getLaunchIntentForPackage(context.packageName)?.let {
            PendingIntent.getActivity(context, 0, it, PendingIntent.FLAG_IMMUTABLE)
        }

    const val PERMISSION = Manifest.permission.POST_NOTIFICATIONS
}

/** Runs [Expiry.check] once a day. */
class ExpiryWorker(context: Context, parameters: WorkerParameters) :
    Worker(context, parameters) {
    override fun doWork(): Result = try {
        Expiry.check(applicationContext)
        Result.success()
    } catch (_: Exception) {
        // The storage is full, or the Keystore isn't ready. Android would put
        // the exception in its log.
        Result.retry()
    }
}
