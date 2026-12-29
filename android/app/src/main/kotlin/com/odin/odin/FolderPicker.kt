package com.odin.odin

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentResolver
import android.content.Intent
import android.net.Uri
import android.os.Handler
import android.os.Looper
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import android.system.ErrnoException
import android.system.OsConstants
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.UUID
import java.util.concurrent.Executors

/**
 * "Folder" on the Send page (FileService in Dart). Android lets an app read a picked folder only
 * through its documents provider, so Odin copies it into cache/shared, where Dart and
 * [OdinActivity] already clean up. Main thread only, apart from the copy.
 */
class FolderPicker(private val activity: Activity, messenger: BinaryMessenger) {
    companion object {
        const val REQUEST = 0x0D1F
        private const val COPY_BUFFER_BYTES = 1 shl 20
        private val copier = Executors.newSingleThreadExecutor()
        private val main = Handler(Looper.getMainLooper())
    }

    private class PickException(val code: String) : Exception(code)

    private class Pick(val result: MethodChannel.Result, val maxFiles: Int, val maxBytes: Long) {
        @Volatile
        var cancelled = false
    }

    private class Entry(val uri: Uri, val path: String, val size: Long)

    private val channel = MethodChannel(messenger, "com.odin.odin/picker")
    private var pick: Pick? = null

    init {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "folder" -> start(call, result)
                "cancel" -> {
                    pick?.let {
                        it.cancelled = true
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
        pick?.cancelled = true
        pick = null
    }

    private fun start(call: MethodCall, result: MethodChannel.Result) {
        if (pick != null) return result.error("already_active", null, null)
        val next = Pick(
            result,
            call.argument<Number>("maxFiles")?.toInt() ?: Int.MAX_VALUE,
            call.argument<Number>("maxBytes")?.toLong() ?: Long.MAX_VALUE,
        )
        pick = next
        try {
            @Suppress("DEPRECATION")
            activity.startActivityForResult(Intent(Intent.ACTION_OPEN_DOCUMENT_TREE), REQUEST)
        } catch (e: ActivityNotFoundException) {
            finish(next) { error("unreadable", "no folder picker", null) }
        }
    }

    /** Answers Dart once. A pick that was cancelled or answered already is not [pick] any more. */
    private fun finish(of: Pick, answer: MethodChannel.Result.() -> Unit) {
        if (pick !== of) return
        pick = null
        of.result.answer()
    }

    fun onResult(resultCode: Int, data: Intent?) {
        val now = pick ?: return
        val tree = data?.data
        if (resultCode != Activity.RESULT_OK || tree == null) return finish(now) { success(null) }
        val resolver = activity.applicationContext.contentResolver
        val dir = File(File(activity.applicationContext.cacheDir, "shared"), UUID.randomUUID().toString())
        copier.execute {
            val outcome = runCatching { copy(resolver, tree, dir, now) }
            if (outcome.isFailure || now.cancelled) dir.deleteRecursively()
            main.post {
                finish(now) {
                    outcome.onSuccess { success(it) }.onFailure {
                        Log.w("OdinPicker", "folder failed: ${it.javaClass.simpleName}")
                        error(codeOf(it), null, null)
                    }
                }
            }
        }
    }

    private fun codeOf(e: Throwable): String {
        if (e is PickException) return e.code
        val full = generateSequence(e) { it.cause }.any { it is ErrnoException && it.errno == OsConstants.ENOSPC }
        return if (full) "disk_full" else "unreadable"
    }

    private fun copy(resolver: ContentResolver, tree: Uri, dir: File, pick: Pick): String? {
        val rootId = DocumentsContract.getTreeDocumentId(tree)
        val rootUri = DocumentsContract.buildDocumentUriUsingTree(tree, rootId)
        val name = resolver.query(rootUri, arrayOf(Document.COLUMN_DISPLAY_NAME), null, null, null)
            ?.use { if (it.moveToFirst()) it.getString(0) else null }
        val root = File(dir, OdinActivity.safeName(name))
        if (!root.mkdirs()) throw IOException("no cache folder")

        val entries = list(resolver, tree, rootId, pick)
        val total = entries.sumOf { it.size }
        var done = 0L
        var percent = -1
        val buffer = ByteArray(COPY_BUFFER_BYTES)
        for (entry in entries) {
            val target = File(root, entry.path)
            target.parentFile?.mkdirs()
            val input = resolver.openInputStream(entry.uri) ?: throw IOException("no input stream")
            input.use { source ->
                target.outputStream().use { out ->
                    while (true) {
                        if (pick.cancelled) return null
                        val read = source.read(buffer)
                        if (read < 0) break
                        out.write(buffer, 0, read)
                        done += read
                        // Providers may not know a file's size up front.
                        if (done > pick.maxBytes) throw PickException("too_large")
                        val now = if (total > 0) (done * 100 / total).toInt().coerceAtMost(100) else 0
                        if (now > percent) {
                            percent = now
                            main.post {
                                if (this.pick === pick) channel.invokeMethod("progress", now / 100.0)
                            }
                        }
                    }
                }
            }
        }
        return if (pick.cancelled) null else root.path
    }

    /** Every file below [rootId], with its path inside the folder. */
    private fun list(resolver: ContentResolver, tree: Uri, rootId: String, pick: Pick): List<Entry> {
        val entries = mutableListOf<Entry>()
        var total = 0L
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
                ),
                null, null, null,
            ) ?: throw IOException("no listing")
            children.use {
                while (it.moveToNext()) {
                    val childId = it.getString(0)
                    val path = prefix + freeName(OdinActivity.safeName(it.getString(1)), used)
                    if (it.getString(2) == Document.MIME_TYPE_DIR) {
                        folders.add(childId to "$path/")
                        continue
                    }
                    val size = if (it.isNull(3)) 0L else it.getLong(3)
                    entries.add(Entry(DocumentsContract.buildDocumentUriUsingTree(tree, childId), path, size))
                    total += size
                    if (entries.size > pick.maxFiles) throw PickException("too_many")
                    if (total > pick.maxBytes) throw PickException("too_large")
                }
            }
        }
        return entries
    }

    /** Google Drive allows two files with one name in a folder. */
    private fun freeName(name: String, used: MutableSet<String>): String {
        if (used.add(name.lowercase())) return name
        val dot = name.lastIndexOf('.').takeIf { it > 0 } ?: name.length
        var n = 2
        while (true) {
            val next = "${name.substring(0, dot)} ($n)${name.substring(dot)}"
            if (used.add(next.lowercase())) return next
            n++
        }
    }
}
