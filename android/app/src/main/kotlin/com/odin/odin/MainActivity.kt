package com.odin.odin

import android.Manifest
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.OpenableColumns
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    private var shareChannel: MethodChannel? = null
    private val copier = Executors.newSingleThreadExecutor()
    private val main = Handler(Looper.getMainLooper())

    /** Copied shares that Dart has not taken yet. Main thread only. */
    private val pendingShares = mutableListOf<Map<String, String>>()

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        shareChannel = MethodChannel(messenger, "com.odin.odin/share").apply {
            setMethodCallHandler { call, result ->
                if (call.method == "take") {
                    result.success(pendingShares.toList())
                    pendingShares.clear()
                } else {
                    result.notImplemented()
                }
            }
        }

        MethodChannel(messenger, "com.odin.odin/transfers").setMethodCallHandler { call, result ->
            try {
                when (call.method) {
                    "start" -> {
                        askForNotificationsOnce()
                        TransferService.start(this, call.argument("text")!!, call.argument("upload")!!)
                    }
                    "update" -> TransferService.update(call.argument("text")!!, call.argument("upload")!!)
                    "stop" -> TransferService.stop()
                    else -> return@setMethodCallHandler result.notImplemented()
                }
                result.success(null)
            } catch (e: Exception) {
                // Android 12+ refuses to start a foreground service from the
                // background, and Android 15 after the dataSync time limit.
                result.error("transfer_service", e.message, null)
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        // A recreated activity, or one reopened from Recents, gets its old
        // share intent again; only a fresh launch carries a new share.
        val fromHistory = (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (savedInstanceState == null && !fromHistory) receiveShare(intent)
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveShare(intent)
    }

    override fun onDestroy() {
        copier.shutdown()
        super.onDestroy()
    }

    private fun askForNotificationsOnce() {
        if (Build.VERSION.SDK_INT < 33) return
        val prefs = getSharedPreferences("odin_transfers", MODE_PRIVATE)
        if (prefs.getBoolean("asked_notifications", false)) return
        prefs.edit().putBoolean("asked_notifications", true).apply()
        if (checkSelfPermission(Manifest.permission.POST_NOTIFICATIONS) != PackageManager.PERMISSION_GRANTED) {
            // Transfers run either way; without it the notification is hidden.
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    private fun receiveShare(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        val uris = sharedUris(intent)
        // Copy off the main thread: a shared video can be gigabytes.
        copier.execute {
            cleanOldShares()
            // Shared text has no file; an empty name tells Dart so.
            val results = if (uris.isEmpty()) listOf(mapOf("error" to "")) else uris.map { copyShared(it) }
            main.post {
                pendingShares.addAll(results)
                shareChannel?.invokeMethod("shared", null)
            }
        }
    }

    @Suppress("DEPRECATION")
    private fun sharedUris(intent: Intent): List<Uri> = when (intent.action) {
        Intent.ACTION_SEND -> listOfNotNull(
            if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else intent.getParcelableExtra(Intent.EXTRA_STREAM)
        )
        Intent.ACTION_SEND_MULTIPLE ->
            (if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
            else intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM))?.filterNotNull().orEmpty()
        else -> emptyList()
    }

    /** Streams [uri] into its own folder under the cache, keeping its name. */
    private fun copyShared(uri: Uri): Map<String, String> {
        val name = displayName(uri)
        val dir = File(sharesDir(), UUID.randomUUID().toString())
        return try {
            // Never copy our own private files on another app's say-so:
            // file:// paths and our own FileProvider are refused.
            if (uri.scheme != "content" || uri.authority.orEmpty().startsWith(packageName)) {
                throw SecurityException("refused $uri")
            }
            dir.mkdirs()
            val target = File(dir, name)
            contentResolver.openInputStream(uri)!!.use { input ->
                target.outputStream().use { input.copyTo(it, 1 shl 16) }
            }
            mapOf("path" to target.path)
        } catch (e: Exception) {
            dir.deleteRecursively() // A full disk leaves a partial copy.
            mapOf("error" to name)
        }
    }

    private fun displayName(uri: Uri): String {
        val raw = try {
            contentResolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use {
                if (it.moveToFirst()) it.getString(0) else null
            }
        } catch (e: Exception) {
            null
        } ?: uri.lastPathSegment
        // The name comes from another app: keep only a plain file name.
        val name = raw?.substringAfterLast('/')?.substringAfterLast('\\')?.trim().orEmpty()
        return if (name.isEmpty() || name == "." || name == "..") "shared-file" else name
    }

    private fun sharesDir() = File(cacheDir, "shared")

    /** Drops copies older than two days; an unfinished upload lives 24 hours. */
    private fun cleanOldShares() {
        val cutoff = System.currentTimeMillis() - 2 * 24 * 60 * 60 * 1000L
        sharesDir().listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
    }
}
