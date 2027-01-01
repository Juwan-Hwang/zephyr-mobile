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

    /** gather + core accepted the bodies (what CoreEngine does on `runtimeConfigForWith` OK). */
    private fun SingboxResources.ok(list: List<KernelResource>, fetch: (String, Long) -> ByteArray) = gather(list, fetch).let { g -> g.validate { it } }

    @Test fun mirrorFirstThenUrl() {
        val calls = ArrayList<String>()
        val r = SingboxResources().ok(listOf(res("a", mirror = "https://m/a"))) { u, _ -> calls += u; if (u.contains("//m/")) error("down") else byteArrayOf(1) }
        assertEquals(listOf("https://m/a", "https://x/a"), calls)
        assertEquals("a", r.single().key)
        assertEquals(listOf<Byte>(1), r.single().bytes.toList())
    }

    @Test fun cachedUntilInterval() {
        var now = 0L
        val g = SingboxResources { now }
        var n = 0
        val list = listOf(res("a", interval = 10uL))
        g.ok(list) { _, _ -> n++; byteArrayOf(1) }
        now = 9_000; g.ok(list) { _, _ -> n++; byteArrayOf(1) }
        assertEquals(1, n)
        now = 11_000; g.ok(list) { _, _ -> n++; byteArrayOf(2) }
        assertEquals(2, n)
    }

    @Test fun staleCacheWhenFetchFails_noCacheLeavesOut() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 1uL), res("b"))
        g.ok(listOf(list[0])) { _, _ -> byteArrayOf(7) }
        now = 5_000
        val out = g.ok(list) { _, _ -> error("offline") }
        assertEquals(listOf("a"), out.map { it.key })
        assertEquals(7.toByte(), out[0].bytes[0])
    }

    @Test fun overMaxBytesDropped() {
        val out = SingboxResources().ok(listOf(res("a", max = 2uL), res("b", max = 2uL))) { u, _ -> if (u.endsWith("/a")) ByteArray(3) else ByteArray(2) }
        assertEquals(listOf("b"), out.map { it.key })
        assertEquals(2, out.single().bytes.size)
    }

    @Test fun aggregateCapAcrossBodies() {
        // §27.j: 128 MiB across all bodies. Each read is capped at what is left; once spent, nothing more is fetched.
        val mib = 1024L * 1024
        val caps = ArrayList<Long>()
        val sizes = mapOf("a" to 60 * mib, "b" to 60 * mib, "c" to 20 * mib, "d" to 1L)
        val out = SingboxResources().ok(listOf(res("a"), res("b"), res("c", max = (200 * mib).toULong()), res("d"))) { u, max ->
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
        g.ok(listOf(res("a"))) { _, _ -> ByteArray(big) }
        var asked = 0
        val out = g.ok(listOf(res("a"), res("b"))) { _, _ -> asked++; ByteArray(1) }
        assertEquals(listOf("a"), out.map { it.key })
        assertEquals(0, asked) // budget spent by the cached body: b is not fetched, core reports it missing
    }

    @Test fun olderConcurrentFetchDoesNotOverwriteNewer() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 10uL))
        // The outer fetch starts first; while it is in flight a newer gather fetches and stores "2"; the outer finishes last.
        g.ok(list) { _, _ ->
            now = 1
            g.ok(list) { _, _ -> byteArrayOf(2) }
            byteArrayOf(1)
        }
        now = 2
        val again = g.ok(list) { _, _ -> error("cached") }
        assertEquals(listOf<Byte>(2), again.single().bytes.toList())
    }

    @Test fun expiredUnusedKeysEvicted() {
        var now = 0L
        val g = SingboxResources { now }
        g.ok(listOf(res("old", interval = 10uL))) { _, _ -> byteArrayOf(1) }
        now = 5_000; g.ok(listOf(res("new"))) { _, _ -> byteArrayOf(1) }
        assertEquals(setOf("old", "new"), g.cachedKeys()) // not expired yet: kept as a fallback
        now = 11_000; g.ok(listOf(res("new"))) { _, _ -> byteArrayOf(1) }
        assertEquals(setOf("new"), g.cachedKeys())
    }

    // ── Core validation gates the cache ─────────────────────────────────────────────────────────────

    /** Core stand-in: rejects any body whose first byte is 0 (a "bad" rule set). */
    private fun core(bodies: List<com.zephyr.core.mobile.KernelResourceBody>): List<Byte> {
        if (bodies.any { it.bytes.firstOrNull() == 0.toByte() }) throw IllegalStateException("kernel_unsupported: bad rule set")
        return bodies.map { it.bytes[0] }
    }

    @Test fun rejectedBodyIsNotCached_fetchedAgainNextTime() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 3600uL))
        var n = 0
        assertFailsWith<IllegalStateException> { g.gather(list) { _, _ -> n++; byteArrayOf(0) }.validate(build = ::core) }
        assertTrue(g.cachedKeys().isEmpty()) // nothing to fall back to, and the bad body was not kept
        now = 1_000
        assertEquals(listOf<Byte>(5), g.gather(list) { _, _ -> n++; byteArrayOf(5) }.validate(build = ::core))
        assertEquals(2, n) // fetched again well within intervalSecs
        now = 2_000
        assertEquals(listOf<Byte>(5), g.gather(list) { _, _ -> n++; error("cached") }.validate(build = ::core))
        assertEquals(2, n) // the accepted body is cached
    }

    @Test fun rejectedRefreshKeepsLastGoodBody_andRetriesWithIt() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 10uL), res("b", interval = 3600uL))
        assertEquals(listOf<Byte>(1, 2), g.gather(list) { u, _ -> if (u.endsWith("/a")) byteArrayOf(1) else byteArrayOf(2) }.validate(build = ::core))
        now = 11_000 // a expired; its refresh comes back bad
        val got = g.gather(list) { u, _ -> if (u.endsWith("/a")) byteArrayOf(0) else error("b is cached") }
        assertEquals(listOf<Byte>(0, 2), got.bodies.map { it.bytes[0] })
        assertEquals(listOf<Byte>(1, 2), got.previous!!.map { it.bytes[0] })
        var retried = 0
        assertEquals(listOf<Byte>(1, 2), got.validate(onRetry = { retried++ }, build = ::core)) // ran on the last good body
        assertEquals(1, retried)
        // The last good body stays cached (not replaced by the bad one, not re-stamped): still stale, so a later refresh
        // is tried again and, once good, replaces it.
        now = 12_000
        var asked = 0
        assertEquals(listOf<Byte>(9, 2), g.gather(list) { u, _ -> asked++; if (u.endsWith("/a")) byteArrayOf(9) else error("b is cached") }.validate(build = ::core))
        assertEquals(1, asked)
        now = 13_000
        assertEquals(listOf<Byte>(9, 2), g.gather(list) { _, _ -> error("cached") }.validate(build = ::core))
    }

    @Test fun retryFailureThrowsFirstError_noPreviousMeansNoRetry() {
        val g = SingboxResources { 0L }
        var calls = 0
        val e = assertFailsWith<IllegalStateException> {
            g.gather(listOf(res("a"))) { _, _ -> byteArrayOf(0) }.validate(onRetry = { error("no retry without a previous body") }) { b -> calls++; core(b) }
        }
        assertEquals(1, calls)
        assertTrue(e.message!!.contains("bad rule set"))
        // With a previous body that core also rejects now, the first (fresh) error is thrown and nothing is cached.
        var now = 0L
        val h = SingboxResources { now }
        h.gather(listOf(res("a", interval = 1uL))) { _, _ -> byteArrayOf(3) }.validate { it }
        now = 5_000
        val first = IllegalStateException("fresh rejected")
        val thrown = assertFailsWith<IllegalStateException> {
            h.gather(listOf(res("a", interval = 1uL))) { _, _ -> byteArrayOf(4) }.validate<Unit> { b -> if (b[0].bytes[0] == 4.toByte()) throw first else error("old rejected") }
        }
        assertTrue(thrown === first)
        assertEquals("old rejected", thrown.suppressed.single().message)
        assertEquals(listOf<Byte>(3), h.gather(listOf(res("a", interval = 1uL))) { _, _ -> error("offline") }.bodies.single().bytes.toList())
    }

    @Test fun fallbackIsBuiltApartFromTheFreshBudget() {
        // Cached a = 100 MiB, b = 20 MiB. a's refresh grows to 120 MiB (bad), leaving 8 MiB: b no longer fits this
        // gather, but the previous set (120 MiB) does, so the retry still gets both last good bodies.
        val mib = 1024 * 1024
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 10uL), res("b", interval = 3600uL))
        g.gather(list) { u, _ -> if (u.endsWith("/a")) ByteArray(100 * mib) { 1 } else ByteArray(20 * mib) { 2 } }.commit()
        now = 11_000
        val got = g.gather(list) { u, max -> if (u.endsWith("/a")) ByteArray(120 * mib) else throw java.io.IOException("too large for $max") }
        assertEquals(listOf("a"), got.bodies.map { it.key })
        assertEquals(listOf("a" to 100 * mib, "b" to 20 * mib), got.previous!!.map { it.key to it.bytes.size })
    }

    @Test fun commitKeepsOlderConcurrentFetchRule() {
        var now = 0L
        val g = SingboxResources { now }
        val list = listOf(res("a", interval = 10uL))
        val older = g.gather(list) { _, _ -> byteArrayOf(1) } // started first, validated last
        now = 1
        g.gather(list) { _, _ -> byteArrayOf(2) }.commit()
        older.commit()
        now = 2
        assertEquals(listOf<Byte>(2), g.gather(list) { _, _ -> error("cached") }.bodies.single().bytes.toList())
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
