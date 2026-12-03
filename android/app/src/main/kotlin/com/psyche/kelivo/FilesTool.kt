package com.psyche.kelivo

import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets

internal class FilesToolException(val code: String, override val message: String) : Exception(message)

internal object FilesTool {
    const val MAX_TEXT_BYTES = 1_048_576
    const val DEFAULT_LIST_LIMIT = 200
    const val MAX_LIST_LIMIT = 1000

    fun parseLimit(raw: Any?): Int {
        val value = when (raw) {
            is Int -> raw
            is Long -> raw.toInt()
            is Double -> if (raw % 1.0 == 0.0) raw.toInt() else null
            is String -> raw.trim().toIntOrNull()
            else -> null
        }
        return (value ?: DEFAULT_LIST_LIMIT).coerceIn(1, MAX_LIST_LIMIT)
    }

    fun resolve(raw: String, root: File): File {
        val text = raw.trim()
        if (text.isEmpty()) {
            throw FilesToolException("INVALID_ARGS", "'path' is required.")
        }
        val rootCanonical = runCatching { root.canonicalFile }.getOrElse {
            throw FilesToolException("INVALID_PATH", "Cannot resolve the shared storage root.")
        }
        val target = when {
            text == "/sdcard" || text == "/storage/emulated/0" -> rootCanonical
            text.startsWith("/sdcard/") -> File(rootCanonical, text.removePrefix("/sdcard/"))
            text.startsWith("/storage/emulated/0/") -> File(text)
            text.startsWith("/") -> throw FilesToolException(
                "OUTSIDE_SHARED_STORAGE",
                "Only shared storage (/storage/emulated/0) is accessible.",
            )
            else -> File(rootCanonical, text)
        }
        val canonical = runCatching { target.canonicalFile }.getOrElse {
            throw FilesToolException("INVALID_PATH", "Cannot resolve the requested path.")
        }
        val rootPath = rootCanonical.path.trimEnd(File.separatorChar)
        if (canonical.path != rootPath &&
            !canonical.path.startsWith(rootPath + File.separator)
        ) {
            throw FilesToolException(
                "OUTSIDE_SHARED_STORAGE",
                "Only shared storage (/storage/emulated/0) is accessible.",
            )
        }
        val relative = canonical.path
            .removePrefix(rootPath)
            .trimStart(File.separatorChar)
            .replace(File.separatorChar, '/')
        if (relative == "Android/data" || relative.startsWith("Android/data/") ||
            relative == "Android/obb" || relative.startsWith("Android/obb/")
        ) {
            throw FilesToolException(
                "OUTSIDE_SHARED_STORAGE",
                "Android/data and Android/obb of other apps are not accessible.",
            )
        }
        return canonical
    }

    fun list(file: File, limit: Int): Pair<List<File>, Boolean> {
        if (!file.exists()) throw FilesToolException("NOT_FOUND", "Directory does not exist.")
        if (!file.isDirectory) throw FilesToolException("NOT_A_DIRECTORY", "Not a directory.")
        val children = file.listFiles()
            ?: throw FilesToolException("IO_ERROR", "Cannot list this directory.")
        val sorted = children.sortedWith(
            compareByDescending<File> { it.isDirectory }.thenBy { it.name.lowercase() },
        )
        return sorted.take(limit) to (sorted.size > limit)
    }

    /** Returns text and whether the file was truncated at [MAX_TEXT_BYTES]. */
    fun readText(file: File): Pair<String, Boolean> {
        if (!file.exists()) throw FilesToolException("NOT_FOUND", "File does not exist.")
        if (file.isDirectory) throw FilesToolException("IS_DIRECTORY", "Path is a directory.")
        val output = ByteArrayOutputStream()
        var remaining = MAX_TEXT_BYTES + 1
        val buffer = ByteArray(8192)
        runCatching {
            FileInputStream(file).use { input ->
                while (remaining > 0) {
                    val read = input.read(buffer, 0, minOf(buffer.size, remaining))
                    if (read <= 0) break
                    output.write(buffer, 0, read)
                    remaining -= read
                }
            }
        }.getOrElse {
            throw FilesToolException("IO_ERROR", it.message ?: "Cannot read this file.")
        }
        val bytes = output.toByteArray()
        val truncated = bytes.size > MAX_TEXT_BYTES
        val data = if (truncated) bytes.copyOf(MAX_TEXT_BYTES) else bytes
        if (data.any { it == 0.toByte() }) {
            throw FilesToolException("NOT_TEXT", "This file is not UTF-8 text.")
        }
        val decoder = StandardCharsets.UTF_8.newDecoder()
            .onMalformedInput(CodingErrorAction.REPORT)
            .onUnmappableCharacter(CodingErrorAction.REPORT)
        val text = try {
            decoder.decode(ByteBuffer.wrap(data)).toString()
        } catch (_: CharacterCodingException) {
            throw FilesToolException("NOT_TEXT", "This file is not UTF-8 text.")
        }
        return text to truncated
    }

    /** Returns true when the file was created, false when it overwrote. */
    fun writeText(file: File, content: String, overwrite: Boolean): Boolean {
        if (file.isDirectory) throw FilesToolException("IS_DIRECTORY", "Path is a directory.")
        val bytes = content.toByteArray(StandardCharsets.UTF_8)
        if (bytes.size > MAX_TEXT_BYTES) {
            throw FilesToolException("TOO_LARGE", "Text exceeds the 1 MB write limit.")
        }
        val existed = file.exists()
        if (existed && !overwrite) {
            throw FilesToolException("EXISTS", "File already exists; pass overwrite=true.")
        }
        file.parentFile?.let { parent ->
            if (!parent.exists() && !parent.mkdirs()) {
                throw FilesToolException("IO_ERROR", "Cannot create the parent directory.")
            }
        }
        runCatching {
            FileOutputStream(file).use { it.write(bytes) }
        }.getOrElse {
            throw FilesToolException("IO_ERROR", it.message ?: "Cannot write this file.")
        }
        return !existed
    }

    /** Returns true when the directory was created, false when it already existed. */
    fun mkdir(file: File, recursive: Boolean): Boolean {
        if (file.exists()) {
            if (file.isDirectory) return false
            throw FilesToolException("EXISTS", "A file with this name already exists.")
        }
        val created = if (recursive) file.mkdirs() else file.mkdir()
        if (!created) {
            throw FilesToolException("IO_ERROR", "Cannot create this directory.")
        }
        return true
    }

    fun copy(source: File, target: File, overwrite: Boolean) {
        if (!source.exists()) throw FilesToolException("NOT_FOUND", "Source does not exist.")
        if (!source.isFile) throw FilesToolException("IS_DIRECTORY", "Only files can be copied.")
        if (source.canonicalPath == target.canonicalPath) {
            throw FilesToolException("INVALID_ARGS", "Source and destination are the same.")
        }
        if (target.exists() && !overwrite) {
            throw FilesToolException("EXISTS", "Destination exists; pass overwrite=true.")
        }
        if (target.isDirectory) {
            throw FilesToolException("IS_DIRECTORY", "Destination is a directory.")
        }
        target.parentFile?.let { parent ->
            if (!parent.exists() && !parent.mkdirs()) {
                throw FilesToolException("IO_ERROR", "Cannot create the destination directory.")
            }
        }
        runCatching {
            source.copyTo(target, overwrite = true)
        }.getOrElse {
            throw FilesToolException("IO_ERROR", it.message ?: "Cannot copy this file.")
        }
    }

    fun move(source: File, target: File, overwrite: Boolean) {
        if (!source.exists()) throw FilesToolException("NOT_FOUND", "Source does not exist.")
        if (!source.isFile) throw FilesToolException("IS_DIRECTORY", "Only files can be moved.")
        if (source.canonicalPath == target.canonicalPath) {
            throw FilesToolException("INVALID_ARGS", "Source and destination are the same.")
        }
        if (target.exists() && !overwrite) {
            throw FilesToolException("EXISTS", "Destination exists; pass overwrite=true.")
        }
        if (target.isDirectory) {
            throw FilesToolException("IS_DIRECTORY", "Destination is a directory.")
        }
        target.parentFile?.let { parent ->
            if (!parent.exists() && !parent.mkdirs()) {
                throw FilesToolException("IO_ERROR", "Cannot create the destination directory.")
            }
        }
        if (source.renameTo(target)) return
        runCatching {
            source.copyTo(target, overwrite = true)
            if (!source.delete()) {
                throw FilesToolException("IO_ERROR", "Copied but could not remove the source.")
            }
        }.getOrElse {
            if (it is FilesToolException) throw it
            throw FilesToolException("IO_ERROR", it.message ?: "Cannot move this file.")
        }
    }

    fun delete(file: File, recursive: Boolean) {
        if (!file.exists()) throw FilesToolException("NOT_FOUND", "Path does not exist.")
        if (file.isDirectory) {
            if (!recursive && file.list()?.isNotEmpty() == true) {
                throw FilesToolException(
                    "NOT_EMPTY",
                    "Directory is not empty; pass recursive=true to delete it.",
                )
            }
            if (!file.deleteRecursively()) {
                throw FilesToolException("IO_ERROR", "Cannot delete this directory.")
            }
            return
        }
        if (!file.delete()) {
            throw FilesToolException("IO_ERROR", "Cannot delete this file.")
        }
    }
}