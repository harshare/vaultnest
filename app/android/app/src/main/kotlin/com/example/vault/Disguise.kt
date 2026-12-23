package com.example.vault

import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager

/**
 * The app's icon and name on the home screen. There are two activities with a
 * launcher entry, and exactly one is enabled: [MainActivity] ("vault") or
 * [CalculatorActivity] ("Calculator").
 *
 * Not `activity-alias` entries, because `flutter run` and the integration
 * tests only find a launcher entry on a real activity.
 *
 * Android remembers the choice, also when the app's data is cleared, so it
 * isn't stored anywhere else.
 */
internal object Disguise {
    fun isOn(context: Context): Boolean =
        context.packageManager.getComponentEnabledSetting(calculator(context)) ==
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED

    /** Android closes the activity that gets disabled, so finish it yourself. */
    fun set(context: Context, on: Boolean) {
        val vault = ComponentName(context, MainActivity::class.java)
        val calculator = calculator(context)
        // The new entry first: a stop in between leaves two, never none.
        if (on) {
            enable(context, calculator, true)
            enable(context, vault, false)
        } else {
            enable(context, vault, true)
            enable(context, calculator, false)
        }
        Expiry.matchDisguise(context)
    }

    private fun enable(context: Context, component: ComponentName, on: Boolean) =
        context.packageManager.setComponentEnabledSetting(
            component,
            if (on) {
                PackageManager.COMPONENT_ENABLED_STATE_ENABLED
            } else {
                PackageManager.COMPONENT_ENABLED_STATE_DISABLED
            },
            PackageManager.DONT_KILL_APP,
        )

    private fun calculator(context: Context) =
        ComponentName(context, CalculatorActivity::class.java)
}

/** [MainActivity] under another icon and name. Flutter shows the calculator. */
class CalculatorActivity : MainActivity()
