package com.odin.odin

import android.Manifest
import android.app.Activity
import android.app.AlertDialog
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * Keeps the process alive while Dart uploads or downloads, with one ongoing
 * notification. The transfer itself runs in the app's Dart isolate. Every
 * method runs on the main thread. The text never holds a code or a filename.
 */
class TransferService : Service() {
    companion object {
        private const val CHANNEL = "transfers"
        private const val NOTIFICATION_ID = 1
        private const val DONE_CHANNEL = "transfers_done"
        private const val DONE_ID = 2
        private const val ACTION_CANCEL = "com.odin.odin.TRANSFER_CANCEL"
        private const val ACTION_COPY = "com.odin.odin.TRANSFER_COPY"

        private var text = ""
        private var upload = true
        /** False once Dart asked to stop, even if the service hasn't started yet. */
        private var wanted = false
        private var running: TransferService? = null
        private var onActiveChanged: (() -> Unit)? = null

        // Native -> Dart: cancel, copyLink, timeout. Dart -> native: finished.
        // Opened on the messenger of the activity that starts a transfer, so
        // MainActivity needs no change.
        private var events: MethodChannel? = null
        private var eventsMessenger: BinaryMessenger? = null
        private var appContext: Context? = null

        private fun bind(context: Context) {
            appContext = context.applicationContext
            // getFlutterEngine is protected and MainActivity is not ours to edit.
            // ponytail: reflection; MainActivity should pass its messenger instead.
            val engine = try {
                FlutterActivity::class.java.getDeclaredMethod("getFlutterEngine")
                    .apply { isAccessible = true }
                    .invoke(context as? FlutterActivity ?: return) as? FlutterEngine
            } catch (_: Exception) {
                null
            }
            val messenger = engine?.dartExecutor?.binaryMessenger ?: return
            if (messenger === eventsMessenger) return
            events?.setMethodCallHandler(null)
            eventsMessenger = messenger
            events = MethodChannel(messenger, "com.odin.odin/transfer_events").apply {
                setMethodCallHandler { call, result ->
                    if (call.method == "finished") {
                        try {
                            postFinished(
                                call.argument("text") ?: "",
                                call.argument("upload") ?: true,
                                call.argument("canCopy") ?: false,
                            )
                        } catch (_: Exception) {
                        }
                        result.success(null)
                    } else {
                        result.notImplemented()
                    }
                }
            }
        }

        private fun openApp(context: Context) = PendingIntent.getActivity(
            context, 0,
            Intent(context, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        private fun serviceAction(context: Context, action: String, code: Int) = PendingIntent.getService(
            context, code,
            Intent(context, TransferService::class.java).setAction(action),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )

        /** A normal notification after the transfer ended while the app was away. */
        @Suppress("DEPRECATION")
        private fun postFinished(text: String, upload: Boolean, canCopy: Boolean) {
            val context = appContext ?: return
            val manager = context.getSystemService(NotificationManager::class.java)
            val builder = if (Build.VERSION.SDK_INT >= 26) {
                if (manager.getNotificationChannel(DONE_CHANNEL) == null) {
                    manager.createNotificationChannel(
                        NotificationChannel(DONE_CHANNEL, "Finished transfers", NotificationManager.IMPORTANCE_DEFAULT)
                    )
                }
                Notification.Builder(context, DONE_CHANNEL)
            } else {
                Notification.Builder(context)
            }
            if (canCopy) builder.addAction(0, "Copy link", serviceAction(context, ACTION_COPY, 2))
            manager.notify(
                DONE_ID,
                builder
                    .setSmallIcon(if (upload) android.R.drawable.stat_sys_upload_done else android.R.drawable.stat_sys_download_done)
                    .setContentTitle("Odin")
                    .setContentText(text)
                    .setContentIntent(openApp(context))
                    .setAutoCancel(true)
                    .build()
            )
        }

        /** Asks once, with a one-line reason, the first time a transfer starts. */
        fun askForNotificationsOnce(activity: Activity) {
            if (Build.VERSION.SDK_INT < 33 || activity.isFinishing || activity.isDestroyed) return
            val prefs = activity.getSharedPreferences("odin_transfers", Context.MODE_PRIVATE)
            if (prefs.getBoolean("asked_notifications", false)) return
            prefs.edit().putBoolean("asked_notifications", true).apply()
            if (activity.checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED) return
            // Transfers run either way; without it the notification is hidden.
            AlertDialog.Builder(activity)
                .setMessage("Allow notifications so Odin can show progress and tell you when a transfer is done.")
                .setPositiveButton("Continue") { _, _ ->
                    if (!activity.isFinishing && !activity.isDestroyed) {
                        activity.requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
                    }
                }
                .setNegativeButton("Not now", null)
                .show()
        }

        /** True while Dart has a transfer going. */
        val active get() = wanted

        fun setActiveListener(listener: (() -> Unit)?) {
            onActiveChanged = listener
        }

        private fun setWanted(value: Boolean) {
            if (wanted == value) return
            wanted = value
            onActiveChanged?.invoke()
        }

        fun start(context: Context, text: String, upload: Boolean) {
            bind(context)
            this.text = text
            this.upload = upload
            setWanted(true)
            if (running == null) {
                val intent = Intent(context, TransferService::class.java)
                try {
                    if (Build.VERSION.SDK_INT >= 26) context.startForegroundService(intent)
                    else context.startService(intent)
                } catch (e: Exception) {
                    if (running == null) setWanted(false)
                    throw e
                }
            } else {
                running?.show()
            }
        }

        fun update(text: String, upload: Boolean) {
            this.text = text
            this.upload = upload
            running?.show()
        }

        fun stop() {
            setWanted(false)
            running?.finish()
        }
    }

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        // A notification button, not the start of a transfer: tell Dart.
        val action = intent?.action
        if (action == ACTION_CANCEL || action == ACTION_COPY) {
            events?.invokeMethod(if (action == ACTION_CANCEL) "cancel" else "copyLink", null)
            if (running == null) stopSelf()
            return START_NOT_STICKY
        }
        // startForeground must follow startForegroundService, even if Dart
        // already asked to stop.
        try {
            val notification = build()
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                startForeground(NOTIFICATION_ID, notification)
            }
        } catch (_: Exception) {
            setWanted(false)
            finish()
            return START_NOT_STICKY
        }
        if (running == null) {
            running = this
            acquireLocks()
        }
        if (!wanted) finish()
        // If the process dies, so does the transfer: don't come back with a
        // stale notification. Unfinished uploads resume when the app opens.
        return START_NOT_STICKY
    }

    /** Android 15+: dataSync gets about 6 hours a day. Dart pauses; uploads resume later. */
    override fun onTimeout(startId: Int, fgsType: Int) {
        events?.invokeMethod("timeout", null)
        setWanted(false)
        finish()
    }

    override fun onDestroy() {
        if (running === this) {
            running = null
            setWanted(false)
        }
        releaseLocks()
        super.onDestroy()
    }

    private fun releaseLocks() {
        wakeLock?.takeIf { it.isHeld }?.release()
        wifiLock?.takeIf { it.isHeld }?.release()
        wakeLock = null
        wifiLock = null
    }

    private fun finish() {
        if (running === this) running = null
        releaseLocks()
        stopForeground(STOP_FOREGROUND_REMOVE)
        stopSelf()
    }

    private fun show() {
        getSystemService(NotificationManager::class.java).notify(NOTIFICATION_ID, build())
    }

    @Suppress("DEPRECATION")
    private fun build(): Notification {
        val builder = if (Build.VERSION.SDK_INT >= 26) {
            val manager = getSystemService(NotificationManager::class.java)
            if (manager.getNotificationChannel(CHANNEL) == null) {
                manager.createNotificationChannel(
                    NotificationChannel(CHANNEL, "Transfers", NotificationManager.IMPORTANCE_LOW)
                )
            }
            Notification.Builder(this, CHANNEL)
        } else {
            Notification.Builder(this).setPriority(Notification.PRIORITY_LOW)
        }
        if (Build.VERSION.SDK_INT >= 31) {
            builder.setForegroundServiceBehavior(Notification.FOREGROUND_SERVICE_IMMEDIATE)
        }
        return builder
            .addAction(0, "Cancel", serviceAction(this, ACTION_CANCEL, 1))
            .setSmallIcon(if (upload) android.R.drawable.stat_sys_upload else android.R.drawable.stat_sys_download)
            .setContentTitle("Odin")
            .setContentText(text)
            .setContentIntent(openApp(this))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
    }

    private fun acquireLocks() {
        releaseLocks()
        // Without these the CPU and Wi-Fi sleep with the screen off.
        wakeLock = getSystemService(PowerManager::class.java)
            .newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "odin:transfer")
            .apply { acquire(6 * 60 * 60 * 1000L) }
        @Suppress("DEPRECATION")
        wifiLock = (applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager)
            ?.createWifiLock(WifiManager.WIFI_MODE_FULL_HIGH_PERF, "odin:transfer")
            ?.apply { acquire() }
    }
}
