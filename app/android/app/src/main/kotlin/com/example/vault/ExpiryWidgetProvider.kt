package com.example.vault

import android.appwidget.AppWidgetManager
import android.appwidget.AppWidgetProvider
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.view.View
import android.widget.RemoteViews
import java.util.TimeZone

/**
 * The widget: how many documents expire in the next 90 days. It shows that,
 * and names, only if the user chose so in the vault, because anyone who holds
 * the phone can put it on the home screen.
 */
class ExpiryWidgetProvider : AppWidgetProvider() {
    /** Also called when the phone has started. */
    override fun onUpdate(context: Context, manager: AppWidgetManager, ids: IntArray) {
        manager.updateAppWidget(ids, views(context))
    }

    internal companion object {
        private const val MAX_NAMES = 4

        fun refresh(context: Context) {
            // No manager on devices without widgets.
            val manager = AppWidgetManager.getInstance(context) ?: return
            val ids = manager.getAppWidgetIds(component(context))
            if (ids.isNotEmpty()) manager.updateAppWidget(ids, views(context))
        }

        /**
         * While it isn't available, Android removes it from home screens and
         * from the list to choose from.
         */
        fun setAvailable(context: Context, available: Boolean) {
            val state = if (available) {
                PackageManager.COMPONENT_ENABLED_STATE_DEFAULT
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            }
            val component = component(context)
            val packages = context.packageManager
            if (packages.getComponentEnabledSetting(component) == state) return
            // In case the launcher keeps showing what it had.
            if (!available) refresh(context)
            packages.setComponentEnabledSetting(component, state, PackageManager.DONT_KILL_APP)
        }

        private fun component(context: Context) =
            ComponentName(context, ExpiryWidgetProvider::class.java)

        private fun views(context: Context): RemoteViews {
            val views = RemoteViews(context.packageName, R.layout.expiry_widget)
            if (Disguise.isOn(context)) {
                views.setViewVisibility(R.id.widget, View.INVISIBLE)
                return views
            }
            views.setViewVisibility(R.id.widget, View.VISIBLE)
            Expiry.openApp(context)?.let { views.setOnClickPendingIntent(R.id.widget, it) }

            val plan = ExpiryFile.of(context).read()
            if (plan == null || plan.widget == WidgetMode.off) {
                views.setViewVisibility(R.id.count, View.GONE)
                views.setViewVisibility(R.id.names, View.GONE)
                views.setTextViewText(R.id.label, context.getString(R.string.widget_off))
                return views
            }
            val today = ExpiryPlan.localDay(System.currentTimeMillis(), TimeZone.getDefault())
            val soon = plan.soon(today)
            views.setViewVisibility(R.id.count, View.VISIBLE)
            views.setTextViewText(R.id.count, soon.size.toString())
            views.setTextViewText(
                R.id.label,
                context.resources.getQuantityString(R.plurals.widget_label, soon.size),
            )
            val names = if (plan.widget == WidgetMode.names) names(context, soon, today) else ""
            views.setViewVisibility(R.id.names, if (names.isEmpty()) View.GONE else View.VISIBLE)
            views.setTextViewText(R.id.names, names)
            return views
        }

        private fun names(context: Context, soon: List<ExpiringDocument>, today: Long): String {
            val lines = soon.take(MAX_NAMES).map {
                val left = (it.day - today).toInt()
                val time = if (left == 0) {
                    context.getString(R.string.today)
                } else {
                    context.resources.getQuantityString(R.plurals.days, left, left)
                }
                "${it.name.orEmpty()} · $time"
            }
            val more = soon.size - lines.size
            return (if (more > 0) lines + context.getString(R.string.more, more) else lines)
                .joinToString("\n")
        }
    }
}
