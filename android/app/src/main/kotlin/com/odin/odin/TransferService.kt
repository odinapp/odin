package com.odin.odin

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager

/**
 * Keeps the process alive while Dart uploads or downloads, with one ongoing
 * notification. The transfer itself runs in the app's Dart isolate. Every
 * method runs on the main thread. The text never holds a code or a filename.
 */
class TransferService : Service() {
    companion object {
        private const val CHANNEL = "transfers"
        private const val NOTIFICATION_ID = 1

        private var text = ""
        private var upload = true
        /** False once Dart asked to stop, even if the service hasn't started yet. */
        private var wanted = false
        private var running: TransferService? = null
        private var onActiveChanged: (() -> Unit)? = null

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

    /** Android 15+: dataSync gets about 6 hours a day. Stop; uploads resume later. */
    override fun onTimeout(startId: Int, fgsType: Int) {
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
        val open = PendingIntent.getActivity(
            this, 0,
            Intent(this, MainActivity::class.java),
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
        return builder
            .setSmallIcon(if (upload) android.R.drawable.stat_sys_upload else android.R.drawable.stat_sys_download)
            .setContentTitle("Odin")
            .setContentText(text)
            .setContentIntent(open)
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
