package com.odin.odin

import android.app.AlarmManager
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Schedules local reminders 3 hours before finished links expire (lib/services/link_reminders.dart).
 *
 * ponytail: alarms are lost on a reboot until Odin is opened again; add a BOOT_COMPLETED receiver if that matters.
 */
object LinkReminders {
    private const val PREFS = "link_reminders"
    private const val KEY_IDS = "ids"
    internal const val CHANNEL = "link_reminders"
    internal const val NOTIFICATION_ID = 3
    internal const val EXTRA_ID = "id"
    internal const val EXTRA_TITLE = "title"
    internal const val EXTRA_TEXT = "text"

    private fun status(context: Context): String {
        val manager = context.getSystemService(NotificationManager::class.java) ?: return "off"
        if (!manager.areNotificationsEnabled()) return "off"
        if (Build.VERSION.SDK_INT >= 26) {
            val channel = manager.getNotificationChannel(CHANNEL)
            if (channel != null && channel.importance == NotificationManager.IMPORTANCE_NONE) {
                return "off"
            }
        }
        return "on"
    }

    fun handle(context: Context, call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "status", "request" -> result.success(status(context))
            "sync" -> {
                val raw = call.arguments as? List<*>
                    ?: return result.error("link_reminders", "expected list", null)
                sync(context, raw)
                result.success(null)
            }
            else -> result.notImplemented()
        }
    }

    private fun reminderIntent(context: Context, id: String) =
        Intent(context, LinkReminderReceiver::class.java).apply {
            data = Uri.fromParts("odin-reminder", id, null)
        }

    private fun sync(context: Context, raw: List<*>) {
        val alarms = context.getSystemService(AlarmManager::class.java) ?: return
        val prefs = context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)
        val previous = prefs.getStringSet(KEY_IDS, null)?.toSet().orEmpty()
        val now = System.currentTimeMillis()
        val enabled = status(context) == "on"

        data class Entry(val id: String, val at: Long, val title: String, val text: String)
        val wanted = if (!enabled) {
            emptyList()
        } else {
            buildList {
                for (item in raw) {
                    val map = item as? Map<*, *> ?: continue
                    val id = map["id"] as? String ?: continue
                    if (id.isEmpty()) continue
                    val at = (map["at"] as? Number)?.toLong() ?: continue
                    val title = map["title"] as? String ?: continue
                    val text = map["text"] as? String ?: continue
                    if (at <= now) continue
                    add(Entry(id, at, title, text))
                }
            }
        }
        val nextIds = wanted.map { it.id }.toSet()

        for (id in previous - nextIds) {
            val pi = PendingIntent.getBroadcast(
                context, 0,
                reminderIntent(context, id),
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_NO_CREATE,
            )
            if (pi != null) {
                alarms.cancel(pi)
                pi.cancel()
            }
        }

        for (entry in wanted) {
            val intent = reminderIntent(context, entry.id).apply {
                putExtra(EXTRA_ID, entry.id)
                putExtra(EXTRA_TITLE, entry.title)
                putExtra(EXTRA_TEXT, entry.text)
            }
            val pi = PendingIntent.getBroadcast(
                context, 0,
                intent,
                PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
            )
            alarms.setAndAllowWhileIdle(AlarmManager.RTC_WAKEUP, entry.at, pi)
        }

        prefs.edit().putStringSet(KEY_IDS, nextIds).apply()
    }
}

class LinkReminderReceiver : BroadcastReceiver() {
    @Suppress("DEPRECATION")
    override fun onReceive(context: Context, intent: Intent) {
        val id = intent.getStringExtra(LinkReminders.EXTRA_ID) ?: return
        val title = intent.getStringExtra(LinkReminders.EXTRA_TITLE) ?: return
        val text = intent.getStringExtra(LinkReminders.EXTRA_TEXT) ?: return
        val manager = context.getSystemService(NotificationManager::class.java) ?: return
        if (!manager.areNotificationsEnabled()) return
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            if (manager.getNotificationChannel(LinkReminders.CHANNEL) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(
                        LinkReminders.CHANNEL,
                        "Links about to end",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    )
                )
            }
            Notification.Builder(context, LinkReminders.CHANNEL)
        } else {
            Notification.Builder(context)
        }
        val open = PendingIntent.getActivity(
            context, 0,
            Intent(context, OdinActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        manager.notify(
            id,
            LinkReminders.NOTIFICATION_ID,
            builder
                .setSmallIcon(android.R.drawable.ic_popup_reminder)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(open)
                .setAutoCancel(true)
                .build(),
        )
    }
}
