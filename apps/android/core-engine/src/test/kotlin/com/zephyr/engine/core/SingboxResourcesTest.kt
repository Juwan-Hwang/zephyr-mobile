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
        assertEquals(listOf<Byte>(1), r.single().bytes.toList())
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
        val out = SingboxResources().gather(listOf(res("a", max = 2uL), res("b", max = 2uL))) { u, _ -> if (u.endsWith("/a")) ByteArray(3) else ByteArray(2) }
        assertEquals(listOf("b"), out.map { it.key })
        assertEquals(2, out.single().bytes.size)
    }

    @Test fun aggregateCapAcrossBodies() {
        // §27.j: 128 MiB across all bodies. Each read is capped at what is left; once spent, nothing more is fetched.
        val mib = 1024L * 1024
        val caps = ArrayList<Long>()
        val sizes = mapOf("a" to 60 * mib, "b" to 60 * mib, "c" to 20 * mib, "d" to 1L)
        val out = SingboxResources().gather(listOf(res("a"), res("b"), res("c", max = (200 * mib).toULong()), res("d"))) { u, max ->
            caps += max
            val n = sizes.getValue(u.substringAfterLast('/'))
            if (n > max) throw java.io.IOException("too large") // the fetcher stops at max, never truncates
            ByteArray(n.toInt())
        }
        assertEquals(listOf("a", "b", "d"), out.map { it.key }) // c no longer fits; d still does
        assertTrue(out.sumOf { it.bytes.size.toLong() } <= SingboxResources.DEFAULT_MAX_BYTES)
        assertEquals(listOf(128 * mib, 68 * mib, 8 * mib, 8 * mib), caps)
    }

    @Test fun aggregateCapCountsCacheHits() {
        val g = SingboxResources { 0L }
        val big = SingboxResources.DEFAULT_MAX_BYTES.toInt()
        g.gather(listOf(res("a"))) { _, _ -> ByteArray(big) }
        var asked = 0
        val out = g.gather(listOf(res("a"), res("b"))) { _, _ -> asked++; ByteArray(1) }
        assertEquals(listOf("a"), out.map { it.key })
        assertEquals(0, asked) // budget spent by the cached body: b is not fetched, core reports it missing
    }

    @Test fun olderConcurrentFetchDoesNotOverwriteNewer() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 10uL))
        // The outer fetch starts first; while it is in flight a newer gather fetches and stores "2"; the outer finishes last.
        g.gather(list) { _, _ ->
            now = 1
            g.gather(list) { _, _ -> byteArrayOf(2) }
            byteArrayOf(1)
        }
        now = 2
        val again = g.gather(list) { _, _ -> error("cached") }
        assertEquals(listOf<Byte>(2), again.single().bytes.toList())
    }

    @Test fun expiredUnusedKeysEvicted() {
        var now = 0L
        val g = SingboxResources { now }
        g.gather(listOf(res("old", interval = 10uL))) { _, _ -> byteArrayOf(1) }
        now = 5_000; g.gather(listOf(res("new"))) { _, _ -> byteArrayOf(1) }
        assertEquals(setOf("old", "new"), g.cachedKeys()) // not expired yet: kept as a fallback
        now = 11_000; g.gather(listOf(res("new"))) { _, _ -> byteArrayOf(1) }
        assertEquals(setOf("new"), g.cachedKeys())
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
