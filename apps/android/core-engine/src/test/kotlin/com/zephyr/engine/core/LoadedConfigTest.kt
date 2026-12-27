package com.zephyr.engine.core

import kotlinx.coroutines.test.runTest
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertFalse
import kotlin.test.assertTrue

/** §16.f E33 / desktop f157078f: an auto-update reloads the running core only when its runtime config changed. */
class LoadedConfigTest {
    private val started = "proxies:\n- {name: HK, server: a.example, port: 443}\n"
    private val serverMoved = "proxies:\n- {name: HK, server: b.example, port: 443}\n"

    @Test fun sameContentIsNotReloaded() = runTest {
        val loaded = LoadedConfig().apply { record(started) }
        var calls = 0
        assertEquals(LoadedConfig.Outcome.Skipped, loaded.reload(started, onlyIfChanged = true) { calls++; null })
        assertEquals(0, calls)
    }

    @Test fun changedContentIsReloadedOnceAndRecorded() = runTest {
        // Same node name, new server: the core's diff counts are 0, the config is not.
        val loaded = LoadedConfig().apply { record(started) }
        val sent = mutableListOf<String>()
        assertEquals(LoadedConfig.Outcome.Reloaded, loaded.reload(serverMoved, onlyIfChanged = true) { sent += it; null })
        assertEquals(listOf(serverMoved), sent)
        assertTrue(loaded.isLoaded(serverMoved))
        assertEquals(LoadedConfig.Outcome.Skipped, loaded.reload(serverMoved, onlyIfChanged = true) { sent += it; null })
        assertEquals(1, sent.size)
    }

    @Test fun failedReloadIsTriedAgain() = runTest {
        val loaded = LoadedConfig().apply { record(started) }
        assertEquals(LoadedConfig.Outcome.Failed("zm_reload: bad"), loaded.reload(serverMoved, onlyIfChanged = true) { "zm_reload: bad" })
        assertFalse(loaded.isLoaded(serverMoved))
        var calls = 0
        assertEquals(LoadedConfig.Outcome.Reloaded, loaded.reload(serverMoved, onlyIfChanged = true) { calls++; null })
        assertEquals(1, calls)
    }

    @Test fun explicitReloadIgnoresTheCheck() = runTest {
        // Scene / setting changes ask for a reload regardless (onlyIfChanged = false).
        val loaded = LoadedConfig().apply { record(started) }
        var calls = 0
        assertEquals(LoadedConfig.Outcome.Reloaded, loaded.reload(started, onlyIfChanged = false) { calls++; null })
        assertEquals(1, calls)
    }

    @Test fun nothingRecordedCountsAsChanged() = runTest {
        var calls = 0
        assertEquals(LoadedConfig.Outcome.Reloaded, LoadedConfig().reload(started, onlyIfChanged = true) { calls++; null })
        assertEquals(1, calls)
    }
}

class PendingReloadTest {
    @Test fun nothingQueued() {
        assertEquals(null, PendingReload().take(force = false))
        assertEquals(false, PendingReload().take(force = true))
    }

    @Test fun onlyUpdatesQueuedMaySkip() {
        val p = PendingReload().apply { add(onlyIfChanged = true); add(onlyIfChanged = true) }
        assertEquals(true, p.take(force = false))
        assertEquals(null, p.take(force = false)) // taken once
    }

    @Test fun anyExplicitRequestForcesTheReload() {
        val p = PendingReload().apply { add(onlyIfChanged = true); add(onlyIfChanged = false); add(onlyIfChanged = true) }
        assertEquals(false, p.take(force = false))
        val q = PendingReload().apply { add(onlyIfChanged = true) }
        assertEquals(false, q.take(force = true))
    }
}
