package com.psyche.kelivo

import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertThrows
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import java.io.File

class FilesToolTest {
    private lateinit var root: File

    @Before
    fun setUp() {
        root = java.nio.file.Files.createTempDirectory("files-tool-test").toFile()
    }

    @After
    fun tearDown() {
        root.deleteRecursively()
    }

    @Test
    fun resolvesRelativeAndSdcardPaths() {
        assertEquals(
            File(root, "Download/a.txt").canonicalFile,
            FilesTool.resolve("Download/a.txt", root),
        )
        assertEquals(
            File(root, "Download/a.txt").canonicalFile,
            FilesTool.resolve("/sdcard/Download/a.txt", root),
        )
    }

    @Test
    fun rejectsPathsOutsideSharedRoot() {
        assertEquals(
            "OUTSIDE_SHARED_STORAGE",
            assertThrows(FilesToolException::class.java) {
                FilesTool.resolve("/etc/passwd", root)
            }.code,
        )
        assertEquals(
            "OUTSIDE_SHARED_STORAGE",
            assertThrows(FilesToolException::class.java) {
                FilesTool.resolve("Android/data/com.example", root)
            }.code,
        )
    }

    @Test
    fun writesReadsAndListsText() {
        val file = FilesTool.resolve("notes/a.txt", root)
        assertTrue(FilesTool.writeText(file, "hello", overwrite = false))
        assertFalse(FilesTool.writeText(file, "again", overwrite = true))
        assertEquals("again", FilesTool.readText(file).first)

        val (entries, truncated) = FilesTool.list(root, 10)
        assertEquals(listOf("notes"), entries.map { it.name })
        assertFalse(truncated)
    }

    @Test
    fun refusesOverwriteUnlessRequested() {
        val file = FilesTool.resolve("a.txt", root)
        FilesTool.writeText(file, "one", overwrite = false)
        assertEquals(
            "EXISTS",
            assertThrows(FilesToolException::class.java) {
                FilesTool.writeText(file, "two", overwrite = false)
            }.code,
        )
    }

    @Test
    fun copiesMovesAndDeletes() {
        val source = FilesTool.resolve("a.txt", root)
        FilesTool.writeText(source, "data", overwrite = false)

        val copy = FilesTool.resolve("copy.txt", root)
        FilesTool.copy(source, copy, overwrite = false)
        assertEquals("data", FilesTool.readText(copy).first)

        val moved = FilesTool.resolve("moved.txt", root)
        FilesTool.move(copy, moved, overwrite = false)
        assertFalse(copy.exists())
        assertEquals("data", FilesTool.readText(moved).first)

        val dir = FilesTool.resolve("empty", root)
        assertTrue(FilesTool.mkdir(dir, recursive = false))
        FilesTool.delete(dir, recursive = false)
        assertFalse(dir.exists())
    }

    @Test
    fun refusesToDeleteNonEmptyDirectoryWithoutRecursive() {
        val dir = FilesTool.resolve("dir", root)
        FilesTool.mkdir(dir, recursive = false)
        FilesTool.writeText(File(dir, "child.txt"), "x", overwrite = false)
        assertEquals(
            "NOT_EMPTY",
            assertThrows(FilesToolException::class.java) {
                FilesTool.delete(dir, recursive = false)
            }.code,
        )
        FilesTool.delete(dir, recursive = true)
        assertFalse(dir.exists())
    }

    @Test
    fun readsOnlyUtf8Text() {
        val file = File(root, "binary.bin")
        file.writeBytes(byteArrayOf(0, 1, 2, 3))
        assertEquals(
            "NOT_TEXT",
            assertThrows(FilesToolException::class.java) {
                FilesTool.readText(file)
            }.code,
        )
    }
}