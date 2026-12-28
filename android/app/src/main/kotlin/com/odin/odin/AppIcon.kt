package com.odin.odin

import android.app.ActivityManager
import android.content.ComponentName
import android.content.Context
import android.content.pm.PackageManager
import android.os.PowerManager

/**
 * The launcher icon the user picked (lib/services/app_icon.dart). Each icon is an activity-alias of
 * OdinActivity in the manifest, and only one alias is enabled.
 *
 * Android closes Odin's task when the alias that started it is disabled, so the switch waits until
 * the user leaves, and never happens during a transfer.
 */
object AppIcon {
    private val aliases = mapOf("black" to "MainActivity", "violet" to "VioletIcon", "stickers" to "StickersIcon")

    private fun prefs(context: Context) = context.getSharedPreferences("app_icon", Context.MODE_PRIVATE)

    private fun component(context: Context, icon: String) =
        ComponentName(context.packageName, "com.odin.odin.${aliases.getValue(icon)}")

    private fun isOn(context: Context, icon: String): Boolean =
        when (context.packageManager.getComponentEnabledSetting(component(context, icon))) {
            PackageManager.COMPONENT_ENABLED_STATE_ENABLED -> true
            PackageManager.COMPONENT_ENABLED_STATE_DEFAULT -> icon == "black"
            else -> false
        }

    fun chosen(context: Context): String =
        prefs(context).getString("icon", null)?.takeIf { it in aliases }
            ?: aliases.keys.firstOrNull { isOn(context, it) } ?: "black"

    /** False for a name this version doesn't have. */
    fun choose(context: Context, icon: String?): Boolean {
        if (icon !in aliases) return false
        return prefs(context).edit().putString("icon", icon).commit()
    }

    /** Call when [activity] is no longer visible. */
    fun applyIfLeft(activity: OdinActivity) {
        val wanted = chosen(activity)
        if (aliases.keys.all { isOn(activity, it) == (it == wanted) }) return
        if (TransferService.busy || activity.isChangingConfigurations) return
        // A locked screen, or a file picker or the camera on top of Odin, also stops the activity.
        // The user hasn't left then.
        if (!activity.isFinishing) {
            if (!activity.getSystemService(PowerManager::class.java).isInteractive) return
            val top = topActivity(activity)
            if (top == null || !isOdin(activity, top)) return
        }
        // The new one first, so there is never a moment without an icon.
        for (icon in listOf(wanted) + (aliases.keys - wanted)) {
            activity.packageManager.setComponentEnabledSetting(
                component(activity, icon),
                if (icon == wanted) PackageManager.COMPONENT_ENABLED_STATE_ENABLED
                else PackageManager.COMPONENT_ENABLED_STATE_DISABLED,
                PackageManager.DONT_KILL_APP
            )
        }
    }

    private fun topActivity(activity: OdinActivity): ComponentName? =
        activity.getSystemService(ActivityManager::class.java).appTasks
            // taskInfo throws for a task that closed since, such as IntentTrampoline's.
            .mapNotNull { runCatching { it.taskInfo }.getOrNull() }
            .firstOrNull { it.id == activity.taskId || it.persistentId == activity.taskId }
            ?.topActivity

    private fun isOdin(context: Context, top: ComponentName) =
        top.packageName == context.packageName &&
            (top.className == OdinActivity::class.java.name || aliases.values.any { top.className.endsWith(".$it") })
}
