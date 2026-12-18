package com.odin.odin

import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.FileUtils
import android.os.Handler
import android.os.Looper
import android.os.StatFs
import android.provider.OpenableColumns
import android.util.Log
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.lang.ref.WeakReference
import java.util.UUID
import java.util.concurrent.Executors

class MainActivity : FlutterActivity() {
    companion object {
        private const val MAX_SHARE_BYTES = 5L shl 30
        private const val MAX_NAME_BYTES = 200
        private const val MAX_EXT_BYTES = 20
        private const val COPY_BUFFER_BYTES = 1 shl 20

        private val copier = Executors.newSingleThreadExecutor()
        private val publisher = Executors.newSingleThreadExecutor()
        private val main = Handler(Looper.getMainLooper())

        /** Copied shares that Dart has not taken yet. Main thread only. */
        private val pendingShares = mutableListOf<Map<String, String>>()

        /** The live share channel. Main thread only. */
        private var activeShareChannel: MethodChannel? = null

        /** The MainActivity whose engine owns shares and transfers. Main thread only. */
        private var owner: WeakReference<MainActivity>? = null

        private class ShareTooLargeException : Exception()

        private fun sharesDir(cacheDir: File) = File(cacheDir, "shared")

        /** Drops copies older than two days; an unfinished upload lives 24 hours. */
        private fun cleanOldShares(cacheDir: File) {
            val cutoff = System.currentTimeMillis() - 2 * 24 * 60 * 60 * 1000L
            sharesDir(cacheDir).listFiles()?.filter { it.lastModified() < cutoff }?.forEach { it.deleteRecursively() }
        }

        private fun safeName(raw: String?): String {
            val name = raw.orEmpty().substringAfterLast('/').substringAfterLast('\\')
                .map { if (it < ' ' || it == '\u007F') '_' else it }
                .joinToString("")
                .trim()
            if (name.isEmpty() || name == "." || name == "..") return "shared-file"
            if (name.toByteArray().size <= MAX_NAME_BYTES) return name
            val dot = name.lastIndexOf('.')
            val ext = if (dot > 0 && name.substring(dot).toByteArray().size <= MAX_EXT_BYTES) name.substring(dot) else ""
            val budget = MAX_NAME_BYTES - ext.toByteArray().size
            val stem = StringBuilder()
            var used = 0
            var i = 0
            val full = name.removeSuffix(ext)
            while (i < full.length) {
                val part = String(Character.toChars(full.codePointAt(i)))
                val bytes = part.toByteArray().size
                if (used + bytes > budget) break
                stem.append(part)
                used += bytes
                i += part.length
            }
            return stem.toString() + ext
        }

        private fun copyBounded(input: InputStream, out: OutputStream) {
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            var total = 0L
            while (true) {
                val read = input.read(buffer)
                if (read < 0) break
                total += read
                if (total > MAX_SHARE_BYTES) throw ShareTooLargeException()
                out.write(buffer, 0, read)
            }
        }

        /** Streams [uri] into its own folder under the cache, keeping its name. */
        private fun copyShared(resolver: ContentResolver, cacheDir: File, pkg: String, uri: Uri): Map<String, String> {
            // Never copy our own private files on another app's say-so:
            // file:// paths and our own FileProvider are refused. A user id
            // prefix (work profile shares) is not part of the authority.
            val authority = uri.authority.orEmpty().substringAfterLast('@')
            if (uri.scheme?.equals("content", ignoreCase = true) != true ||
                authority.isEmpty() ||
                authority.equals(pkg, ignoreCase = true) ||
                authority.startsWith("$pkg.", ignoreCase = true)
            ) {
                val reason = when {
                    uri.scheme?.equals("content", ignoreCase = true) != true -> {
                        val label = when (val s = uri.scheme?.lowercase().orEmpty()) {
                            "file", "http", "https", "android.resource" -> s
                            "" -> "none"
                            else -> "other"
                        }
                        "non-content ($label)"
                    }
                    authority.isEmpty() -> "empty authority"
                    else -> "own authority"
                }
                Log.w("OdinShare", "refused: $reason")
                return mapOf("error" to safeName(uri.lastPathSegment))
            }
            var name = safeName(uri.lastPathSegment)
            var size: Long? = null
            try {
                resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use {
                    if (it.moveToFirst()) {
                        val nameIdx = it.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                        val sizeIdx = it.getColumnIndex(OpenableColumns.SIZE)
                        if (nameIdx >= 0 && !it.isNull(nameIdx)) {
                            name = safeName(it.getString(nameIdx))
                        }
                        if (sizeIdx >= 0 && !it.isNull(sizeIdx)) {
                            size = it.getLong(sizeIdx)
                        }
                    }
                }
            } catch (_: Exception) {
            }
            val known = size
            if (known != null && known > MAX_SHARE_BYTES) return mapOf("tooLarge" to name)

            val dir = File(sharesDir(cacheDir), UUID.randomUUID().toString())
            return try {
                dir.mkdirs()
                val target = File(dir, name)
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    val afd = runCatching { resolver.openAssetFileDescriptor(uri, "r") }.getOrNull()
                    if (afd != null) {
                        val statSize = afd.parcelFileDescriptor?.statSize ?: -1L
                        val useZeroCopy = afd.startOffset == 0L &&
                            (afd.declaredLength < 0L || afd.declaredLength == statSize) &&
                            statSize >= 0L
                        if (useZeroCopy && statSize > MAX_SHARE_BYTES) {
                            afd.close()
                            throw ShareTooLargeException()
                        }
                        val input = try {
                            afd.createInputStream()
                        } catch (e: Exception) {
                            runCatching { afd.close() }
                            throw e
                        }
                        input.use { src ->
                            target.outputStream().use { out ->
                                if (useZeroCopy) {
                                    val copied = FileUtils.copy(src, out)
                                    if (copied > MAX_SHARE_BYTES) throw ShareTooLargeException()
                                } else {
                                    copyBounded(src, out)
                                }
                            }
                        }
                    } else {
                        resolver.openInputStream(uri)!!.use { src ->
                            target.outputStream().use { out ->
                                copyBounded(src, out)
                            }
                        }
                    }
                } else {
                    resolver.openInputStream(uri)!!.use { src ->
                        target.outputStream().use { out ->
                            copyBounded(src, out)
                        }
                    }
                }
                mapOf("path" to target.path)
            } catch (e: ShareTooLargeException) {
                dir.deleteRecursively()
                mapOf("tooLarge" to name)
            } catch (e: Exception) {
                Log.w("OdinShare", "copy failed: ${e.javaClass.simpleName}")
                dir.deleteRecursively() // A full disk leaves a partial copy.
                mapOf("error" to name)
            }
        }
    }

    private var shareChannel: MethodChannel? = null
    private var transferChannel: MethodChannel? = null
    private var downloadsChannel: MethodChannel? = null
    private var frameworkHandlesBack = false
    private var duplicate = false
    private val onTransferActiveChanged: () -> Unit = { syncBackHandling() }

    private fun syncBackHandling() {
        if (!isDestroyed) super.setFrameworkHandlesBack(frameworkHandlesBack || TransferService.active)
    }

    // Keep predictive back (Android 16+ default) routed to Flutter while a
    // transfer is active so root Back hits popSystemNavigator instead of finishing.
    override fun setFrameworkHandlesBack(frameworkHandlesBack: Boolean) {
        this.frameworkHandlesBack = frameworkHandlesBack
        syncBackHandling()
    }

    /** Back on the last screen: keep a running transfer alive instead of closing. */
    override fun popSystemNavigator(): Boolean =
        TransferService.active && moveTaskToBack(true)

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        if (duplicate) return
        val messenger = flutterEngine.dartExecutor.binaryMessenger

        // A fresh engine owns no transfers yet; clear any left behind by a dying activity.
        TransferService.setActiveListener(null)
        TransferService.stop()
        TransferService.setActiveListener(onTransferActiveChanged)
        TransferService.attach(messenger)
        syncBackHandling()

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
        activeShareChannel = shareChannel

        downloadsChannel = MethodChannel(messenger, "com.odin.odin/downloads").apply {
            val channel = this
            setMethodCallHandler { call, result ->
                when (call.method) {
                    "publish" -> {
                        val path = call.argument<String>("path")
                            ?: return@setMethodCallHandler result.error("publish", "missing path", null)
                        val src = File(path)
                        val resolver = applicationContext.contentResolver
                        // Off the main thread: a download can be gigabytes.
                        publisher.execute {
                            val outcome = runCatching { PublicDownloads.publish(resolver, src) }
                            main.post {
                                if (downloadsChannel !== channel || isDestroyed) return@post
                                outcome.onSuccess { result.success(it) }
                                    .onFailure {
                                        Log.w("OdinDownloads", "publish failed: ${it.javaClass.simpleName}")
                                        result.error("publish", it.javaClass.simpleName, null)
                                    }
                            }
                        }
                    }
                    "open" -> {
                        val path = call.argument<String>("path")
                            ?: return@setMethodCallHandler result.error("open", "missing path", null)
                        if (isFinishing || isDestroyed) return@setMethodCallHandler result.success(false)
                        val extracted = call.argument<Boolean>("extracted") ?: false
                        try {
                            result.success(PublicDownloads.open(this@MainActivity, path, extracted))
                        } catch (e: Exception) {
                            Log.w("OdinDownloads", "open failed: ${e.javaClass.simpleName}")
                            result.error("open", e.message ?: "Could not open file.", null)
                        }
                    }
                    "share" -> {
                        val path = call.argument<String>("path")
                            ?: return@setMethodCallHandler result.error("share", "missing path", null)
                        if (isFinishing || isDestroyed) return@setMethodCallHandler result.success(false)
                        val extracted = call.argument<Boolean>("extracted") ?: false
                        try {
                            result.success(PublicDownloads.share(this@MainActivity, path, extracted))
                        } catch (e: Exception) {
                            Log.w("OdinDownloads", "share failed: ${e.javaClass.simpleName}")
                            result.error("share", e.message ?: "Could not share file.", null)
                        }
                    }
                    "freeSpace" -> {
                        val path = call.argument<String>("path")
                            ?: return@setMethodCallHandler result.error("freeSpace", "missing path", null)
                        result.success(runCatching { StatFs(path).availableBytes }.getOrNull())
                    }
                    else -> result.notImplemented()
                }
            }
        }
        transferChannel = MethodChannel(messenger, "com.odin.odin/transfers").apply {
            setMethodCallHandler { call, result ->
                if (activeShareChannel !== shareChannel) {
                    result.success(null)
                    return@setMethodCallHandler
                }
                try {
                    when (call.method) {
                        "start" -> {
                            TransferService.askForNotificationsOnce(this@MainActivity)
                            TransferService.start(this@MainActivity, call.argument("text")!!, call.argument("upload")!!)
                        }
                        "update" -> TransferService.update(call.argument("text")!!, call.argument("upload")!!)
                        "stop" -> TransferService.stop()
                        // Back during a transfer: never finish, even if the service was refused.
                        "background" -> moveTaskToBack(true)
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
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        super.cleanUpFlutterEngine(flutterEngine)
        if (duplicate) return
        shareChannel?.setMethodCallHandler(null)
        transferChannel?.setMethodCallHandler(null)
        downloadsChannel?.setMethodCallHandler(null)
        if (activeShareChannel === shareChannel) {
            activeShareChannel = null
            TransferService.setActiveListener(null)
            // The transfer runs in the Dart engine; the service must not outlive it.
            TransferService.stop()
        }
        shareChannel = null
        transferChannel = null
        downloadsChannel = null
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        // singleTop still stacks a second MainActivity when the launcher or the transfer
        // notification fires while a picker, chooser or dialog sits on top of this one. Its
        // engine would stop this one's transfer and resume the same uploads, so it closes in
        // onCreate, before Dart runs (onStart), and the task shows what was on top.
        val other = owner?.get()
        duplicate = other != null && other !== this && !other.isFinishing && !other.isDestroyed
        super.onCreate(savedInstanceState)
        if (duplicate) {
            finish()
            return
        }
        owner = WeakReference(this)
        // A recreated activity, or one reopened from Recents, gets its old
        // share intent again; only a fresh launch carries a new share.
        val fromHistory = (intent.flags and Intent.FLAG_ACTIVITY_LAUNCHED_FROM_HISTORY) != 0
        if (savedInstanceState == null) {
            val appCacheDir = applicationContext.cacheDir
            if (!fromHistory) receiveShare(intent)
            copier.execute { cleanOldShares(appCacheDir) }
        }
    }

    // A duplicate finishes in onCreate, but its engine may still start Dart. Point it at an entry
    // point that does nothing, so it can never boot, resume uploads or touch the router.
    override fun getDartEntrypointFunctionName(): String =
        if (duplicate) "odinDuplicateNoop" else super.getDartEntrypointFunctionName()

    override fun onDestroy() {
        super.onDestroy()
        if (owner?.get() === this) owner = null
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        receiveShare(intent)
    }

    private fun receiveShare(intent: Intent?) {
        if (intent == null) return
        val action = intent.action
        if (action != Intent.ACTION_SEND && action != Intent.ACTION_SEND_MULTIPLE) return
        val uris = sharedUris(intent)
        val resolver = applicationContext.contentResolver
        val appCacheDir = applicationContext.cacheDir
        val pkg = packageName
        // Copy off the main thread: a shared video can be gigabytes.
        copier.execute {
            // Shared text has no file; an empty name tells Dart so.
            val results =
                if (uris.isEmpty()) listOf(mapOf("error" to ""))
                else uris.map { copyShared(resolver, appCacheDir, pkg, it) }
            Log.i("OdinShare", "received ${uris.size} uri(s): ${results.map { it.keys.first() }}")
            main.post {
                pendingShares.addAll(results)
                activeShareChannel?.invokeMethod("shared", null)
            }
            cleanOldShares(appCacheDir)
        }
    }

    @Suppress("DEPRECATION")
    private fun sharedUris(intent: Intent): List<Uri> {
        val streams = when (intent.action) {
            Intent.ACTION_SEND -> listOfNotNull(
                if (Build.VERSION.SDK_INT >= 33) intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else intent.getParcelableExtra(Intent.EXTRA_STREAM)
            )
            Intent.ACTION_SEND_MULTIPLE ->
                (if (Build.VERSION.SDK_INT >= 33) intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                else intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM))?.filterNotNull().orEmpty()
            else -> emptyList()
        }
        if (streams.isNotEmpty()) return streams
        val clip = intent.clipData ?: return emptyList()
        return (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }
    }
}
