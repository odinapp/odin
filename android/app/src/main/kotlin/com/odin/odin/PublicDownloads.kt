package com.odin.odin

import android.content.ContentResolver
import android.content.ContentValues
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import java.io.File
import java.io.IOException

/**
 * Copies a finished download into the public Downloads folder through
 * MediaStore, so it shows up in the Files app. No storage permission is
 * needed on Android 10+. A folder (an extracted archive) keeps its layout.
 */
object PublicDownloads {
    /** The new path, or null where MediaStore Downloads doesn't exist (Android 9 and older). */
    fun publish(resolver: ContentResolver, src: File): String? {
        // ponytail: Android 9 and older keep the app folder; add the legacy
        // WRITE_EXTERNAL_STORAGE path if those devices matter.
        if (Build.VERSION.SDK_INT < 29) return null
        val root = Environment.DIRECTORY_DOWNLOADS
        if (src.isFile) return insert(resolver, src, root)
        val folder = freeFolderName(src.name)
        src.walkTopDown().filter { it.isFile }.forEach { file ->
            val sub = file.parentFile!!.relativeTo(src).path
            insert(resolver, file, listOf(root, folder, sub).filter { it.isNotEmpty() }.joinToString("/"))
        }
        @Suppress("DEPRECATION")
        return File(Environment.getExternalStoragePublicDirectory(root), folder).path
    }

    /** "name", or "name (2)" and up when Downloads already has that folder. */
    private fun freeFolderName(name: String): String {
        @Suppress("DEPRECATION")
        val downloads = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
        if (!File(downloads, name).exists()) return name
        var n = 2
        while (File(downloads, "$name ($n)").exists()) n++
        return "$name ($n)"
    }

    private fun insert(resolver: ContentResolver, file: File, relativePath: String): String {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, file.name)
            put(MediaStore.MediaColumns.RELATIVE_PATH, relativePath)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
            ?: throw IOException("MediaStore refused the file")
        try {
            (resolver.openOutputStream(uri) ?: throw IOException("no output stream")).use { out ->
                file.inputStream().use { it.copyTo(out, 1 shl 16) }
            }
            resolver.update(uri, ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }, null, null)
        } catch (e: Exception) {
            resolver.delete(uri, null, null)
            throw e
        }
        return pathOf(resolver, uri, relativePath)
    }

    /** MediaStore may rename on a clash ("a (1).txt"), so read the name back. */
    private fun pathOf(resolver: ContentResolver, uri: Uri, relativePath: String): String {
        resolver.query(uri, arrayOf(MediaStore.MediaColumns.DISPLAY_NAME), null, null, null)?.use {
            if (it.moveToFirst()) {
                @Suppress("DEPRECATION")
                val storage = Environment.getExternalStorageDirectory()
                return File(File(storage, relativePath), it.getString(0)).path
            }
        }
        throw IOException("MediaStore lost the file")
    }
}
