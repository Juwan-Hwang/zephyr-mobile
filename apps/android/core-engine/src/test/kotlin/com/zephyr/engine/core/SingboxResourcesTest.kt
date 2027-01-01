package com.zephyr.engine.core

import com.zephyr.core.mobile.KernelFile
import com.zephyr.core.mobile.KernelResource
import com.zephyr.core.mobile.KernelResourceKind
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue
import kotlin.test.assertFailsWith
import org.junit.Test
import java.io.File

class SingboxResourcesTest {
    private fun res(key: String, url: String = "https://x/$key", mirror: String? = null, max: ULong? = null, interval: ULong = 3600uL) =
        KernelResource(key, KernelResourceKind.RULE_SET, url, mirror, "srs", null, max, interval, null)

    @Test fun mirrorFirstThenUrl() {
        val calls = ArrayList<String>()
        val r = SingboxResources().gather(listOf(res("a", mirror = "https://m/a"))) { u, _ -> calls += u; if (u.contains("//m/")) error("down") else byteArrayOf(1) }
        assertEquals(listOf("https://m/a", "https://x/a"), calls)
        assertEquals("a", r.single().key)
    }

    @Test fun cachedUntilInterval() {
        var now = 0L
        val g = SingboxResources { now }
        var n = 0
        val list = listOf(res("a", interval = 10uL))
        g.gather(list) { _, _ -> n++; byteArrayOf(1) }
        now = 9_000; g.gather(list) { _, _ -> n++; byteArrayOf(1) }
        assertEquals(1, n)
        now = 11_000; g.gather(list) { _, _ -> n++; byteArrayOf(2) }
        assertEquals(2, n)
    }

    @Test fun staleCacheWhenFetchFails_noCacheLeavesOut() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 1uL), res("b"))
        g.gather(listOf(list[0])) { _, _ -> byteArrayOf(7) }
        now = 5_000
        val out = g.gather(list) { _, _ -> error("offline") }
        assertEquals(listOf("a"), out.map { it.key })
        assertEquals(7.toByte(), out[0].bytes[0])
    }

    @Test fun overMaxBytesDropped() {
        val out = SingboxResources().gather(listOf(res("a", max = 2uL))) { _, _ -> ByteArray(3) }
        assertTrue(out.isEmpty())
    }

    @Test fun safePaths() {
        assertTrue(SingboxResources.safePath("abc.srs"))
        assertFalse(SingboxResources.safePath("../x"))
        assertFalse(SingboxResources.safePath("/x"))
        assertFalse(SingboxResources.safePath("a\\b"))
        assertFalse(SingboxResources.safePath(""))
    }

    @Test fun writeFilesAtomicAndRejectsUnsafe() {
        val home = java.nio.file.Files.createTempDirectory("sb").toFile()
        try {
            SingboxResources.writeFiles(home, listOf(KernelFile("a.srs", byteArrayOf(1, 2))))
            SingboxResources.writeFiles(home, listOf(KernelFile("a.srs", byteArrayOf(3))))
            assertEquals(listOf<Byte>(3), File(home, "a.srs").readBytes().toList())
            assertEquals(listOf("a.srs"), home.list()!!.toList())
            assertFailsWith<IllegalArgumentException> { SingboxResources.writeFiles(home, listOf(KernelFile("ok", byteArrayOf()), KernelFile("../e", byteArrayOf()))) }
            assertFalse(File(home, "ok").exists())
        } finally { home.deleteRecursively() }
    }
}
