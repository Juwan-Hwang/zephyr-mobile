package com.zephyr.engine.core

import com.zephyr.engine.SubscriptionDiff
import kotlinx.coroutines.test.runTest
import org.junit.Test
import kotlin.test.assertEquals
import kotlin.test.assertNull

/** Contract §29.c: a batch of subscription updates reloads a running tunnel at most once, gated by the diffs. */
class SubscriptionReloadTest {
    private fun diff(contentChanged: Boolean, isActive: Boolean) =
        SubscriptionDiff(0, 0, 0, overridesKept = true, scenesRetested = false, contentChanged = contentChanged, isActive = isActive)

    @Test fun emptyBatchDoesNothing() {
        assertNull(SubscriptionReload.onlyIfChanged(emptyList()))
    }

    @Test fun activeBodyChangedReloads() {
        assertEquals(false, SubscriptionReload.onlyIfChanged(listOf(diff(contentChanged = true, isActive = true))))
        // one such diff in a batch is enough; the batch still reloads once
        assertEquals(false, SubscriptionReload.onlyIfChanged(listOf(diff(false, false), diff(true, true), diff(true, false))))
    }

    @Test fun usageOnlyOrOtherSubscriptionFallsBackToConfigText() {
        assertEquals(true, SubscriptionReload.onlyIfChanged(listOf(diff(contentChanged = false, isActive = true))))
        assertEquals(true, SubscriptionReload.onlyIfChanged(listOf(diff(contentChanged = true, isActive = false))))
        assertEquals(true, SubscriptionReload.onlyIfChanged(listOf(diff(false, false), diff(false, true))))
    }

    @Test fun defaultsFromOldCallersFallBackToConfigText() {
        assertEquals(true, SubscriptionReload.onlyIfChanged(listOf(SubscriptionDiff(3, 1, 0, true, true))))
    }

    @Test fun gateDrivesLoadedConfig() = runTest {
        val cfg = "proxies:\n- {name: HK, server: a.example, port: 443}\n"
        val loaded = LoadedConfig().apply { record(cfg) }
        var calls = 0
        // usage-only update, same generated config: skipped
        val usage = SubscriptionReload.onlyIfChanged(listOf(diff(false, true)))!!
        assertEquals(LoadedConfig.Outcome.Skipped, loaded.reload(cfg, usage) { calls++; null })
        // active body changed: reloaded even if the text came out the same
        val changed = SubscriptionReload.onlyIfChanged(listOf(diff(true, true)))!!
        assertEquals(LoadedConfig.Outcome.Reloaded, loaded.reload(cfg, changed) { calls++; null })
        assertEquals(1, calls)
    }
}
