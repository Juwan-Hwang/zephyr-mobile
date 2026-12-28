package com.zephyr.engine.core

import com.zephyr.engine.ErrorCode
import com.zephyr.engine.UnlockBasis
import com.zephyr.engine.UnlockCategory
import com.zephyr.engine.UnlockResult
import com.zephyr.engine.UnlockResults
import com.zephyr.engine.UnlockSpec
import com.zephyr.engine.UnlockSurface
import com.zephyr.engine.UnlockVerdict
import com.zephyr.engine.ZephyrException
import com.zephyr.engine.mock.MockUnlock
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

/** Contract §24: listener answer, proxy URL, core ↔ engine records and the partial-run merge. */
class UnlockMappingTest {
    @Test fun listenerAnswer() {
        val l = UnlockMapping.listener("""{"id":"p1","port":40123,"user":"u","pass":"p"}""")
        assertEquals(ProbeListenerHost.Listener("p1", 40123, "u", "p"), l)
        assertEquals("socks5h://u:p@127.0.0.1:40123", l.proxyUrl())
    }

    @Test fun listenerErrorAndIncompleteAnswersThrow() {
        for (bad in listOf("""{"error":"too many listeners"}""", """{"id":"x","port":0,"user":"u","pass":"p"}""", """{"id":"x"}""", "not json")) {
            try { UnlockMapping.listener(bad); fail("should throw: $bad") } catch (e: ZephyrException) { assertEquals(ErrorCode.INTERNAL, e.code) }
        }
    }

    @Test fun credentialsAreEncodedAndNeverPrinted() {
        val l = ProbeListenerHost.Listener("id", 1080, "a b", "p@ss:/")
        assertEquals("socks5h://a%20b:p%40ss%3A%2F@127.0.0.1:1080", l.proxyUrl())
        assertFalse(l.toString().contains("p@ss"))
    }

    @Test fun coreRoundTripKeepsEveryField() {
        for (r in MockUnlock.results) assertEquals(r, UnlockMapping.result(UnlockMapping.toCore(r)))
    }

    @Test fun inferredMeansListOrInferredBasis() {
        val base = MockUnlock.results.first()
        assertFalse(base.copy(basis = UnlockBasis.SERVICE_RESPONSE).inferred)
        assertTrue(base.copy(basis = UnlockBasis.OFFICIAL_LIST).inferred)
        assertTrue(base.copy(basis = UnlockBasis.INFERRED).inferred)
        assertFalse(base.copy(basis = UnlockBasis.NONE).inferred)
    }

    @Test fun partialRunMergesIntoPreviousInCatalogueOrder() {
        val catalog = listOf("a", "b", "c").map { UnlockSpec(it, it, UnlockCategory.AI, UnlockSurface.WEB) }
        fun r(id: String, v: UnlockVerdict) = UnlockResult(id, id, UnlockCategory.AI, UnlockSurface.WEB, v, UnlockBasis.SERVICE_RESPONSE)
        val old = listOf(r("a", UnlockVerdict.AVAILABLE), r("c", UnlockVerdict.UNDETERMINED), r("gone", UnlockVerdict.AVAILABLE))
        val merged = UnlockResults.merge(old, listOf(r("c", UnlockVerdict.RESTRICTED), r("b", UnlockVerdict.PARTIAL)), catalog)
        assertEquals(listOf("a", "b", "c", "gone"), merged.map { it.id })
        assertEquals(UnlockVerdict.RESTRICTED, merged[2].verdict)
    }
}
