package com.odin.odin

import android.app.Activity
import android.app.DownloadManager
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ContentResolver
import android.content.ContentUris
import android.content.ContentValues
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.FileUtils
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import java.io.File
import java.io.IOException
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.ExecutionException
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Copies a finished download into the public Downloads folder through
 * MediaStore, so it shows up in the Files app. No storage permission is
 * needed on Android 10+. A folder (an extracted archive) keeps its layout.
 */
object PublicDownloads {
    /** MediaStore URIs for recently published paths, keyed by published path. */
    private val publishedUris = ConcurrentHashMap<String, List<Uri>>()
    private const val MAX_CACHED_PATHS = 32
    private const val COPY_BUFFER_BYTES = 1 shl 20
    private val copyPool = Executors.newFixedThreadPool(4) { runnable ->
        Thread(runnable, "OdinDownloadCopy").apply { isDaemon = true }
    }

    /** The new path, or null where MediaStore Downloads doesn't exist (Android 9 and older). */
    fun publish(resolver: ContentResolver, src: File): String? {
        // ponytail: Android 9 and older keep the app folder; add the legacy
        // WRITE_EXTERNAL_STORAGE path if those devices matter.
        if (Build.VERSION.SDK_INT < 29) return null
        val root = Environment.DIRECTORY_DOWNLOADS
        if (src.isFile) {
            val (uri, path) = insertSingle(resolver, src, "$root/")
            remember(path, listOf(uri))
            return path
        }
        if (!src.isDirectory) throw IOException("Source does not exist: ${src.name}")
        val files = src.walkTopDown().filter { it.isFile }.toList()
        if (files.isEmpty()) return null

        val folder = freeFolderName(resolver, src.name)
        val created = ConcurrentLinkedQueue<Uri>()
        try {
            val pending = if (files.size == 1) {
                val file = files[0]
                val sub = file.parentFile!!.relativeTo(src).path
                val relPath = listOf(root, folder, sub)
                    .filter { it.isNotEmpty() }
                    .joinToString("/") + "/"
                val uri = insertPending(resolver, file, relPath)
                created.add(uri)
                listOf(uri to relPath)
            } else {
                val aborted = AtomicBoolean(false)
                val futures = files.map { file ->
                    val sub = file.parentFile!!.relativeTo(src).path
                    val relPath = listOf(root, folder, sub)
                        .filter { it.isNotEmpty() }
                        .joinToString("/") + "/"
                    copyPool.submit(Callable<Pair<Uri, String>> {
                        if (aborted.get()) throw IOException("Publish aborted")
                        val uri = insertPending(resolver, file, relPath)
                        created.add(uri)
                        if (aborted.get()) throw IOException("Publish aborted")
                        uri to relPath
                    })
                }
                var firstError: Exception? = null
                val results = ArrayList<Pair<Uri, String>>(files.size)
                for (future in futures) {
                    try {
                        results.add(future.get())
                    } catch (e: ExecutionException) {
                        aborted.set(true)
                        if (firstError == null) {
                            val cause = e.cause
                            firstError = cause as? Exception
                                ?: IOException(cause?.message ?: "Publish failed", cause)
                        }
                    } catch (e: Exception) {
                        aborted.set(true)
                        if (firstError == null) firstError = e
                    }
                }
                if (firstError != null) throw firstError
                results
            }
            var folderPath: String? = null
            for ((index, entry) in pending.withIndex()) {
                val (uri, relPath) = entry
                clearPending(resolver, uri)
                if (index == 0) {
                    val firstPath = pathOf(resolver, uri, relPath)
                    val depth = files[0].parentFile!!.relativeTo(src).path
                        .split('/').count { it.isNotEmpty() }
                    var dir = File(firstPath).parentFile
                    repeat(depth) { dir = dir?.parentFile }
                    folderPath = dir?.path
                }
            }
            @Suppress("DEPRECATION")
            val resultPath = folderPath
                ?: File(Environment.getExternalStoragePublicDirectory(root), folder).path
            remember(resultPath, pending.map { it.first })
            return resultPath
        } catch (e: Exception) {
            created.forEach { uri -> runCatching { resolver.delete(uri, null, null) } }
            throw e
        }
    }

    /**
     * Opens a download published to MediaStore Downloads without storage
     * permissions. Returns true if handled, false if [path] is not a published
     * Downloads item (caller should fall back). Throws on launch failure.
     */
    fun open(activity: Activity, path: String, extracted: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < 29) return false
        if (extracted) {
            val folder = downloadsRelativeSubpath(path) ?: return false
            val docUri = DocumentsContract.buildDocumentUri(
                "com.android.externalstorage.documents",
                "primary:${Environment.DIRECTORY_DOWNLOADS}/$folder",
            )
            val folderIntent = Intent(Intent.ACTION_VIEW).apply {
                setDataAndType(docUri, DocumentsContract.Document.MIME_TYPE_DIR)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
            try {
                activity.startActivity(folderIntent)
                return true
            } catch (_: Exception) {
                // Fall back to the system Downloads view on ROMs without DocumentsUI dir intent.
            }
            try {
                activity.startActivity(Intent(DownloadManager.ACTION_VIEW_DOWNLOADS))
                return true
            } catch (_: ActivityNotFoundException) {
                throw IOException("No app found to open this folder.")
            }
        }

        val uri = findUris(activity.contentResolver, path, extracted = false).firstOrNull()
            ?: return false
        val mime = mimeTypeOf(activity.contentResolver, uri, path)
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            if (mime == "application/vnd.android.package-archive") {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            } else {
                addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
        }
        try {
            activity.startActivity(intent)
        } catch (_: ActivityNotFoundException) {
            throw IOException("No app found to open this file.")
        }
        return true
    }

    /**
     * Shares a published download directly through its MediaStore content URIs
     * (works on Android 10 without File access, and avoids copying huge files).
     * Returns true if handled, false if no MediaStore URIs were found.
     */
    fun share(activity: Activity, path: String, extracted: Boolean): Boolean {
        if (Build.VERSION.SDK_INT < 29) return false
        val uris = findUris(activity.contentResolver, path, extracted)
        if (uris.isEmpty()) return false
        val resolver = activity.contentResolver
        val title: String
        val intent = if (uris.size == 1) {
            val uri = uris[0]
            // Extracted single-file folders pass the folder path, so read the
            // file's MediaStore name instead of using File(path).name.
            val displayName = displayNameOf(resolver, uri)
            title = displayName ?: File(path).name
            Intent(Intent.ACTION_SEND).apply {
                type = mimeTypeOf(resolver, uri, displayName ?: if (extracted) "" else path)
                putExtra(Intent.EXTRA_STREAM, uri)
                clipData = ClipData.newRawUri(title.takeIf { it.isNotEmpty() }, uri)
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        } else {
            val mimes = uris.map { mimeTypeOf(resolver, it, "") }
            title = "${uris.size} files"
            Intent(Intent.ACTION_SEND_MULTIPLE).apply {
                type = commonMimeType(mimes)
                putParcelableArrayListExtra(Intent.EXTRA_STREAM, ArrayList(uris))
                val clip = ClipData.newRawUri(title, uris[0])
                for (i in 1 until uris.size) clip.addItem(ClipData.Item(uris[i]))
                clipData = clip
                addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
            }
        }
        // Without a title the share sheet shows the content URI's MediaStore id.
        if (title.isNotEmpty()) intent.putExtra(Intent.EXTRA_TITLE, title)
        val chooser = Intent.createChooser(intent, null).apply {
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        activity.startActivity(chooser)
        return true
    }

    private fun displayNameOf(resolver: ContentResolver, uri: Uri): String? =
        try {
            resolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)
                ?.use { cursor ->
                    if (cursor.moveToFirst()) cursor.getString(0)?.takeIf { it.isNotEmpty() } else null
                }
        } catch (_: Exception) {
            null
        }

    private fun remember(path: String, uris: List<Uri>) {
        if (publishedUris.size >= MAX_CACHED_PATHS) publishedUris.clear()
        publishedUris[path] = uris
    }

    private fun downloadsRelativeSubpath(path: String): String? {
        val marker = "/${Environment.DIRECTORY_DOWNLOADS}/"
        val idx = path.indexOf(marker)
        if (idx < 0) return null
        val sub = path.substring(idx + marker.length).trim('/')
        return sub.ifEmpty { null }
    }

    private fun findUris(resolver: ContentResolver, path: String, extracted: Boolean): List<Uri> {
        val cached = publishedUris[path]
        if (!cached.isNullOrEmpty()) {
            val alive = cached.filter { uriExists(resolver, it) }
            if (alive.isNotEmpty()) return alive
            publishedUris.remove(path)
        }
        if (Build.VERSION.SDK_INT < 29) return emptyList()
        val sub = downloadsRelativeSubpath(path) ?: return emptyList()
        val root = Environment.DIRECTORY_DOWNLOADS
        val selection: String
        val args: Array<String>
        if (!extracted) {
            val lastSlash = sub.lastIndexOf('/')
            val relPath = if (lastSlash < 0) "$root/" else "$root/${sub.substring(0, lastSlash)}/"
            val name = if (lastSlash < 0) sub else sub.substring(lastSlash + 1)
            selection =
                "${MediaStore.MediaColumns.RELATIVE_PATH} = ? AND ${MediaStore.MediaColumns.DISPLAY_NAME} = ?"
            args = arrayOf(relPath, name)
        } else {
            // '/' (0x2F) < '0' (0x30) with no character between them: matches
            // "$root/$sub/" and every nested subfolder without LIKE wildcards.
            selection =
                "${MediaStore.MediaColumns.RELATIVE_PATH} >= ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} < ?"
            args = arrayOf("$root/$sub/", "$root/${sub}0")
        }
        val uris = mutableListOf<Uri>()
        try {
            resolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.MediaColumns._ID),
                selection,
                args,
                null,
            )?.use { cursor ->
                while (cursor.moveToNext()) {
                    uris.add(ContentUris.withAppendedId(MediaStore.Downloads.EXTERNAL_CONTENT_URI, cursor.getLong(0)))
                }
            }
        } catch (_: Exception) {
            return emptyList()
        }
        return uris
    }

    private fun uriExists(resolver: ContentResolver, uri: Uri): Boolean =
        try {
            resolver.query(uri, arrayOf(MediaStore.MediaColumns._ID), null, null, null)
                ?.use { it.moveToFirst() } == true
        } catch (_: Exception) {
            false
        }

    private fun mimeTypeOf(resolver: ContentResolver, uri: Uri, path: String): String {
        val fromStore = runCatching { resolver.getType(uri) }.getOrNull()
        if (!fromStore.isNullOrEmpty() && fromStore != "application/octet-stream") {
            return fromStore
        }
        val ext = path.substringAfterLast('.', "").lowercase()
        if (ext.isNotEmpty() && !ext.contains('/')) {
            val fromExt = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext)
            if (!fromExt.isNullOrEmpty()) return fromExt
        }
        return "*/*"
    }

    private fun commonMimeType(mimes: List<String>): String {
        if (mimes.isEmpty()) return "*/*"
        val first = mimes.first()
        if (mimes.all { it == first }) return first
        val base = first.substringBefore('/', "")
        if (base.isNotEmpty() && base != "*" && mimes.all { it.substringBefore('/', "") == base }) {
            return "$base/*"
        }
        return "*/*"
    }

    /** "name", or "name (2)" and up when Downloads already has that folder. */
    private fun freeFolderName(resolver: ContentResolver, name: String): String {
        if (!folderExists(resolver, name)) return name
        var n = 2
        while (folderExists(resolver, "$name ($n)")) n++
        return "$name ($n)"
    }

    private fun folderExists(resolver: ContentResolver, folder: String): Boolean {
        val root = Environment.DIRECTORY_DOWNLOADS
        @Suppress("DEPRECATION")
        val downloads = Environment.getExternalStoragePublicDirectory(root)
        if (File(downloads, folder).exists()) return true
        if (Build.VERSION.SDK_INT < 29) return false
        val selection =
            "(${MediaStore.MediaColumns.RELATIVE_PATH} >= ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} < ?) OR " +
                "(${MediaStore.MediaColumns.RELATIVE_PATH} = ? AND ${MediaStore.MediaColumns.DISPLAY_NAME} = ?)"
        val args = arrayOf("$root/$folder/", "$root/${folder}0", "$root/", folder)
        return try {
            resolver.query(
                MediaStore.Downloads.EXTERNAL_CONTENT_URI,
                arrayOf(MediaStore.MediaColumns._ID),
                selection,
                args,
                null,
            )?.use { it.moveToFirst() } == true
        } catch (_: Exception) {
            false
        }
    }

    private fun insertSingle(resolver: ContentResolver, file: File, relativePath: String): Pair<Uri, String> {
        val uri = insertPending(resolver, file, relativePath)
        try {
            clearPending(resolver, uri)
            return uri to pathOf(resolver, uri, relativePath)
        } catch (e: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            throw e
        }
    }

    private fun insertPending(resolver: ContentResolver, file: File, relativePath: String): Uri {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("MediaStore refused the file")
        try {
            (resolver.openOutputStream(uri) ?: throw IOException("no output stream")).use { out ->
                file.inputStream().use { input ->
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                        FileUtils.copy(input, out)
                    } else {
                        input.copyTo(out, COPY_BUFFER_BYTES)
                    }
                }
            }
        } catch (e: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            throw e
        }
        return uri
    }

    private fun clearPending(resolver: ContentResolver, uri: Uri) {
        val updated = resolver.update(
            uri,
            ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) },
            null,
            null,
        )
        if (updated <= 0) throw IOException("MediaStore refused to publish the file")
    }

    /** MediaStore may rename on a clash ("a (1).txt"), so read the actual path back. */
    private fun pathOf(resolver: ContentResolver, uri: Uri, relativePath: String): String {
        @Suppress("DEPRECATION")
        val projection = arrayOf(
            MediaStore.MediaColumns.DATA,
            MediaStore.MediaColumns.RELATIVE_PATH,
            MediaStore.MediaColumns.DISPLAY_NAME,
        )
        resolver.query(uri, projection, null, null, null)?.use {
            if (it.moveToFirst()) {
                val data = it.getString(0)
                if (!data.isNullOrEmpty()) return data
                val rel = it.getString(1)?.takeIf { s -> s.isNotEmpty() } ?: relativePath
                val name = it.getString(2)
                if (!name.isNullOrEmpty()) {
                    @Suppress("DEPRECATION")
                    val storage = Environment.getExternalStorageDirectory()
                    return File(File(storage, rel), name).path
                }
            }
        }
        throw IOException("MediaStore lost the file")
    }
}
