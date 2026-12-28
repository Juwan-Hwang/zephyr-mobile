package com.zephyr.app.ui.nodes

import com.zephyr.app.R
import com.zephyr.engine.UnlockCategory
import com.zephyr.engine.UnlockSpec
import com.zephyr.engine.UnlockSurface
import com.zephyr.engine.UnlockVerdict
import com.zephyr.engine.mock.MockUnlock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

class UnlockPanelTest {
    @Test fun rowsFollowCatalogueAndKeepUnknownResults() {
        val catalog = listOf(UnlockSpec("netflix", "Netflix", UnlockCategory.STREAMING, UnlockSurface.STREAM), UnlockSpec("new", "New", UnlockCategory.AI, UnlockSurface.WEB))
        val rows = unlockRows(catalog, MockUnlock.results)
        assertEquals(listOf("netflix", "new", "openai_api", "claude", "codex", "gemini"), rows.map { it.id })
        assertNull("not checked yet", rows[1].result)
        assertEquals(UnlockVerdict.PARTIAL, rows[0].result?.verdict)
    }

    @Test fun reasonLabels() {
        val byId = MockUnlock.results.associateBy { it.id }
        assertEquals(R.string.unlock_reason_originals, unlockReasonRes(byId.getValue("netflix")))
        assertEquals(R.string.unlock_reason_blocked, unlockReasonRes(byId.getValue("gemini")))
        assertNull("the service's own code stays raw", unlockReasonRes(byId.getValue("claude")))
        val g = byId.getValue("gemini")
        assertEquals(R.string.unlock_reason_timeout, unlockReasonRes(g.copy(reason = "timeout")))
        assertEquals(R.string.unlock_reason_network, unlockReasonRes(g.copy(reason = "connection refused")))
        assertNull(unlockReasonRes(g.copy(reason = "unrecognised 418")))
    }

    @Test fun noteKeysFromTheSampleHaveText() {
        MockUnlock.results.mapNotNull { it.noteKey }.forEach { assertEquals(true, unlockNoteRes(it) != null) }
        assertNull(unlockNoteRes("from_a_newer_core"))
    }
}
