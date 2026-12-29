package com.odin.odin

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.CancellationSignal
import android.os.Handler
import android.os.Looper
import android.os.OperationCanceledException
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.ErrnoException
import android.system.OsConstants
import android.util.Log
import android.webkit.MimeTypeMap
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.Locale
import java.util.UUID
import java.util.concurrent.Executors

/**
 * "Folder" on the Send page (FileService in Dart). Android lets an app read a picked folder only
 * through its documents provider, so Odin copies it into cache/shared, where Dart and
 * [OdinActivity] already clean up. Main thread only, apart from the copy.
 */
class FolderPicker(private val activity: Activity, messenger: BinaryMessenger) {
    companion object {
        private const val REQUEST_BASE = 0x6D00
        private const val REQUEST_MASK = 0xFF
        private const val COPY_BUFFER_BYTES = 1 shl 20
        private val copier = Executors.newCachedThreadPool()
        private val main = Handler(Looper.getMainLooper())
        private var nextRequest = 0
    }

    private class PickException(val code: String) : Exception(code)

    private class Pick(
        val requestCode: Int,
        val result: MethodChannel.Result,
        val maxFiles: Int,
        val maxBytes: Long,
    ) {
        var awaitingResult = true
        val signal = CancellationSignal()

        @Volatile
        var cancelled = false
    }

    private class Entry(
        val uri: Uri,
        val path: String,
        val size: Long,
        val streamMime: String?,
    )

    private val channel = MethodChannel(messenger, "com.odin.odin/picker")
    private var pick: Pick? = null
    private val staleRequests = mutableSetOf<Int>()

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "folder" -> start(call, result)
                "cancel" -> {
                    pick?.let {
                        cancelPick(it)
                        finish(it) { success(null) }
                    }
                    result.success(null)
                }
                else -> result.notImplemented()
            }
        }
    }

    fun dispose() {
        channel.setMethodCallHandler(null)
        pick?.let { cancelPick(it) }
        pick = null
        staleRequests.clear()
    }

    private fun cancelPick(target: Pick) {
        target.cancelled = true
        target.signal.cancel()
        if (target.awaitingResult) {
            target.awaitingResult = false
            staleRequests.add(target.requestCode)
        }
    }

    private fun start(call: MethodCall, result: MethodChannel.Result) {
        if (pick != null) return result.error("already_active", null, null)
        if (activity.isFinishing || activity.isDestroyed) {
            return result.error("unreadable", null, null)
        }
        val code = REQUEST_BASE + (nextRequest++ and REQUEST_MASK)
        staleRequests.remove(code)
        val next = Pick(
            code,
            result,
            call.argument<Number>("maxFiles")?.toInt() ?: Int.MAX_VALUE,
            call.argument<Number>("maxBytes")?.toLong() ?: Long.MAX_VALUE,
        )
        pick = next
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), code)
        } catch (_: ActivityNotFoundException) {
            next.awaitingResult = false
            finish(next) { error("unreadable", "no folder picker", null) }
        } catch (_: SecurityException) {
            next.awaitingResult = false
            finish(next) { error("unreadable", "folder picker refused", null) }
        }
    }

    /** Answers Dart once. A pick that was cancelled or answered already is not [pick] any more. */
    private fun finish(of: Pick, answer: MethodChannel.Result.() -> Unit): Boolean {
        if (pick !== of) return false
        pick = null
        of.result.answer()
        return true
    }

    fun onResult(requestCode: Int, resultCode: Int, data: Intent?): Boolean {
        if (staleRequests.remove(requestCode)) return true
        val now = pick ?: return false
        if (!now.awaitingResult || now.requestCode != requestCode) return false
        now.awaitingResult = false
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null) {
            finish(now) { success(null) }
            return true
        }
        val resolver = activity.applicationContext.contentResolver
        val dir = File(File(activity.applicationContext.cacheDir, "shared"), UUID.randomUUID().toString())
        copier.execute {
            val outcome = runCatching { copy(resolver, tree, dir, now) }
            val deleted = outcome.isFailure || now.cancelled || outcome.getOrNull() == null
            if (deleted) dir.deleteRecursively()
            main.post {
                val delivered = finish(now) {
                    outcome.onSuccess { success(it) }.onFailure {
                        Log.w("OdinPicker", "folder failed: ${it.javaClass.simpleName}")
                        error(codeOf(it), null, null)
                    }
                }
                if (!delivered && !deleted) {
                    copier.execute { dir.deleteRecursively() }
                }
            }
        }
        return true
    }

    private fun codeOf(e: Throwable): String {
        if (e is PickException) return e.code
        val full = generateSequence(e) { it.cause }.any {
            (it is ErrnoException && it.errno == OsConstants.ENOSPC) ||
                (it is IOException &&
                    (it.message?.contains("ENOSPC", ignoreCase = true) == true ||
                        it.message?.contains("No space left on device", ignoreCase = true) == true))
        }
        return if (full) "disk_full" else "unreadable"
    }

    private fun copy(resolver: ContentResolver, tree: Uri, dir: File, pick: Pick): String? {
        return try {
            val rootId = DocumentsContract.getTreeDocumentId(tree)
            val rootUri = DocumentsContract.buildDocumentUriUsingTree(tree, rootId)
            val rawName = try {
                resolver.query(
                    rootUri,
                    arrayOf(Document.COLUMN_DISPLAY_NAME),
                    null, null, null,
                    pick.signal,
                )?.use {
                    val idx = it.getColumnIndex(Document.COLUMN_DISPLAY_NAME)
                    if (idx >= 0 && it.moveToFirst() && !it.isNull(idx)) it.getString(idx) else null
                }
            } catch (e: OperationCanceledException) {
                throw e
            } catch (_: Exception) {
                null
            }
            val root = File(dir, OdinActivity.safeName(rawName?.takeIf { it.isNotBlank() } ?: "folder"))
            if (!root.mkdirs()) throw IOException("no cache folder")

            val entries = list(resolver, tree, rootId, pick)
            val total = entries.sumOf { it.size }
            var done = 0L
            var percent = -1
            val buffer = ByteArray(COPY_BUFFER_BYTES)
            for ((index, entry) in entries.withIndex()) {
                if (pick.cancelled) return null
                val target = File(root, entry.path)
                target.parentFile?.mkdirs()
                val afd = if (entry.streamMime != null) {
                    resolver.openTypedAssetFileDescriptor(entry.uri, entry.streamMime, null, pick.signal)
                } else {
                    resolver.openAssetFileDescriptor(entry.uri, "r", pick.signal)
                } ?: throw IOException("no input stream")
                afd.use { descriptor ->
                    descriptor.createInputStream().use { source ->
                        target.outputStream().use { out ->
                            while (true) {
                                if (pick.cancelled) return null
                                val read = source.read(buffer)
                                if (read < 0) break
                                out.write(buffer, 0, read)
                                done += read
                                // Providers may not know a file's size up front.
                                if (done > pick.maxBytes) throw PickException("too_large")
                                if (total > 0) {
                                    val now = (done * 100 / total).toInt().coerceAtMost(100)
                                    if (now > percent) {
                                        percent = now
                                        main.post {
                                            if (this.pick === pick) {
                                                channel.invokeMethod("progress", now / 100.0)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                if (total == 0L && entries.isNotEmpty()) {
                    val now = ((index + 1) * 100 / entries.size).coerceAtMost(100)
                    if (now > percent) {
                        percent = now
                        main.post {
                            if (this.pick === pick) {
                                channel.invokeMethod("progress", now / 100.0)
                            }
                        }
                    }
                }
            }
            if (pick.cancelled) null else root.path
        } catch (_: OperationCanceledException) {
            null
        }
    }

    /** Every file below [rootId], with its path inside the folder. */
    private fun list(resolver: ContentResolver, tree: Uri, rootId: String, pick: Pick): List<Entry> {
        val entries = mutableListOf<Entry>()
        var total = 0L
        val visited = mutableSetOf(rootId)
        val folders = ArrayDeque(listOf(rootId to ""))
        while (folders.isNotEmpty()) {
            if (pick.cancelled) return entries
            val (id, prefix) = folders.removeFirst()
            val used = mutableSetOf<String>()
            val children = resolver.query(
                DocumentsContract.buildChildDocumentsUriUsingTree(tree, id),
                arrayOf(
                    Document.COLUMN_DOCUMENT_ID,
                    Document.COLUMN_DISPLAY_NAME,
                    Document.COLUMN_MIME_TYPE,
                    Document.COLUMN_SIZE,
                    Document.COLUMN_FLAGS,
                ),
                null, null, null,
                pick.signal,
            ) ?: throw IOException("no listing")
            children.use {
                val idIdx = it.getColumnIndex(Document.COLUMN_DOCUMENT_ID)
                val nameIdx = it.getColumnIndex(Document.COLUMN_DISPLAY_NAME)
                val mimeIdx = it.getColumnIndex(Document.COLUMN_MIME_TYPE)
                val sizeIdx = it.getColumnIndex(Document.COLUMN_SIZE)
                val flagsIdx = it.getColumnIndex(Document.COLUMN_FLAGS)
                while (it.moveToNext()) {
                    if (pick.cancelled) return entries
                    val childId = if (idIdx >= 0 && !it.isNull(idIdx)) it.getString(idIdx) else null
                    if (childId.isNullOrEmpty()) continue
                    val rawName = if (nameIdx >= 0 && !it.isNull(nameIdx)) it.getString(nameIdx) else null
                    val mime = if (mimeIdx >= 0 && !it.isNull(mimeIdx)) it.getString(mimeIdx) else null
                    if (mime == Document.MIME_TYPE_DIR) {
                        if (visited.add(childId)) {
                            val path = prefix + freeName(OdinActivity.safeName(rawName), used, isDir = true)
                            folders.add(childId to "$path/")
                        }
                        continue
                    }
                    val flags = if (flagsIdx >= 0 && !it.isNull(flagsIdx)) it.getInt(flagsIdx) else 0
                    val childUri = DocumentsContract.buildDocumentUriUsingTree(tree, childId)
                    var streamMime: String? = null
                    var displayName = OdinActivity.safeName(rawName)
                    if ((flags and Document.FLAG_VIRTUAL_DOCUMENT) != 0) {
                        streamMime = resolver.getStreamTypes(childUri, "*/*")?.firstOrNull()
                            ?: throw IOException("virtual document not streamable")
                        val ext = MimeTypeMap.getSingleton().getExtensionFromMimeType(streamMime)
                        if (!ext.isNullOrEmpty() && !displayName.endsWith(".$ext", ignoreCase = true)) {
                            displayName = OdinActivity.safeName("$displayName.$ext")
                        }
                    }
                    val path = prefix + freeName(displayName, used, isDir = false)
                    val rawSize = if (sizeIdx >= 0 && !it.isNull(sizeIdx)) it.getLong(sizeIdx) else 0L
                    val size = rawSize.coerceAtLeast(0L)
                    if (size > pick.maxBytes - total) throw PickException("too_large")
                    entries.add(Entry(childUri, path, size, streamMime))
                    total += size
                    if (entries.size > pick.maxFiles) throw PickException("too_many")
                }
            }
        }
        return entries
    }

    /** Google Drive allows two files with one name in a folder. */
    private fun freeName(name: String, used: MutableSet<String>, isDir: Boolean): String {
        if (used.add(name.lowercase(Locale.ROOT))) return name
        val dot = if (isDir) name.length else name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
        var n = 2
        while (true) {
            val next = "${name.substring(0, dot)} ($n)${name.substring(dot)}"
            if (used.add(next.lowercase(Locale.ROOT))) return next
            n++
        }
    }
}
