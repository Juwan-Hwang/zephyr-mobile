package com.zephyr.engine.core

import kotlinx.coroutines.test.runTest
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull
import kotlin.test.assertTrue

/** §27.d / §27.j: every sing-box render carries a fresh controller secret; §29.c: unchanged refreshes do not restart. */
class SingboxReloadTest {
    private fun render(server: String, secret: String) = CoreEngine.SingboxConfig(
        """{"outbounds":[{"tag":"HK","server":"$server"}],"experimental":{"clash_api":{"external_controller":"127.0.0.1:19190","secret":"$secret"}}}""",
        ControllerEndpoint(tcp = "127.0.0.1:19190", secret = secret),
        setOf("dropped-$secret"),
    )

    private val s1 = "0123456789abcdef0123456789abcdef"
    private val s2 = "fedcba9876543210fedcba9876543210"

    @Test fun secretAloneIsNotAChange() = runTest {
        val first = render("a.example", s1)
        val loaded = LoadedConfig().apply { record(first.json, first.controller.secret) }
        val next = render("a.example", s2)
        assertTrue(loaded.isLoaded(next.json, next.controller.secret))
        var reloads = 0
        val published = ArrayList<CoreEngine.SingboxConfig>()
        assertNull(SingboxReload.apply(loaded, next, onlyIfChanged = true, zsReload = { reloads++; null }, publish = { published += it }))
        assertEquals(0, reloads) // skipped: the running kernel (and its secret) stays
        assertTrue(published.isEmpty())
    }

    @Test fun realChangeReloadsAndPublishesNewController() = runTest {
        val first = render("a.example", s1)
        val loaded = LoadedConfig().apply { record(first.json, first.controller.secret) }
        val next = render("b.example", s2)
        val sent = ArrayList<String>()
        val published = ArrayList<CoreEngine.SingboxConfig>()
        assertNull(SingboxReload.apply(loaded, next, onlyIfChanged = true, zsReload = { sent += it; null }, publish = { published += it }))
        assertEquals(listOf(next.json), sent) // the kernel gets the JSON with the new secret
        assertEquals(s2, published.single().controller.secret)
        assertEquals(setOf("dropped-$s2"), published.single().dropped)
    }

    @Test fun forcedReloadOfSameConfigStillPublishesItsSecret() = runTest {
        val first = render("a.example", s1)
        val loaded = LoadedConfig().apply { record(first.json, first.controller.secret) }
        val next = render("a.example", s2)
        val published = ArrayList<CoreEngine.SingboxConfig>()
        assertNull(SingboxReload.apply(loaded, next, onlyIfChanged = false, zsReload = { null }, publish = { published += it }))
        assertEquals(s2, published.single().controller.secret)
    }

    @Test fun failedReloadPublishesNothing() = runTest {
        val first = render("a.example", s1)
        val loaded = LoadedConfig().apply { record(first.json, first.controller.secret) }
        val next = render("b.example", s2)
        val published = ArrayList<CoreEngine.SingboxConfig>()
        assertEquals("zs_reload: bad", SingboxReload.apply(loaded, next, onlyIfChanged = true, zsReload = { "zs_reload: bad" }, publish = { published += it }))
        assertTrue(published.isEmpty())
        // Not recorded: the next unchanged refresh tries again.
        var calls = 0
        SingboxReload.apply(loaded, render("b.example", s1), onlyIfChanged = true, zsReload = { calls++; null }, publish = {})
        assertEquals(1, calls)
    }

    @Test fun mihomoComparisonUnchangedWithoutVolatile() {
        assertEquals(LoadedConfig.digestOf("x: 1"), LoadedConfig.digestOf("x: 1", null))
        assertTrue(LoadedConfig.digestOf("s: $s1") != LoadedConfig.digestOf("s: $s2"))
        assertEquals(LoadedConfig.digestOf("s: $s1", s1), LoadedConfig.digestOf("s: $s2", s2))
    }
}
