package com.zephyr.engine.mock

import com.zephyr.engine.ErrorCode
import com.zephyr.engine.ZephyrException
import kotlinx.coroutines.runBlocking
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonNull
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.long
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Assume.assumeTrue
import org.junit.Test
import java.io.File

/** Contract §24 mock: the desktop's shared sample, same answer every time, saved per node. */
class MockUnlockTest {
    private fun engine() = MockEngine(clock = { 0L }, latencyScale = 0.0)

    /** Field by field against `check-results.json` (snake_case → camelCase, `note` / `verification` dropped). */
    @Test fun matchesDesktopSharedSample() {
        val fixtures = System.getProperty("zephyr.fixtures").orEmpty()
        val f = File(fixtures, "../../vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json")
        assumeTrue("vendor/zephyr not checked out", fixtures.isNotEmpty() && f.isFile)
        val arr = Json.parseToJsonElement(f.readText()).jsonArray
        assertEquals(arr.size, MockUnlock.results.size)
        arr.map { it.jsonObject }.zip(MockUnlock.results).forEach { (o, r) ->
            fun s(k: String) = o[k]?.takeUnless { it is JsonNull }?.jsonPrimitive?.contentOrNull
            fun e(name: String) = name.lowercase().replace("_", "")
            assertEquals(s("id"), r.id)
            assertEquals(s("name"), r.name)
            assertEquals(e(s("category")!!), e(r.category.name))
            assertEquals(e(s("surface")!!), e(r.surface.name))
            assertEquals(e(s("verdict")!!), e(r.verdict.name))
            assertEquals(e(s("basis")!!), e(r.basis.name))
            assertEquals(s("region"), r.region)
            assertEquals(s("reason"), r.reason)
            assertEquals(s("note_key"), r.noteKey)
            assertEquals((o["evidence"] as JsonArray).map { it.jsonObject.let { ev -> ev["request"]!!.jsonPrimitive.content to ev["observed"]!!.jsonPrimitive.content } },
                r.evidence.map { it.request to it.observed })
            assertEquals(o["elapsed_ms"]!!.jsonPrimitive.long, r.elapsedMs)
            assertEquals(s("verified_at"), r.verifiedAt)
            assertEquals(o["rule_stale"]!!.jsonPrimitive.boolean, r.ruleStale)
            assertTrue((o as JsonObject).containsKey("note"))
        }
    }

    @Test fun runIsDeterministicAndSaved() = runBlocking {
        val e = engine()
        assertTrue(e.unlockResults(7).isEmpty())
        val first = e.runUnlock(7)
        assertEquals(MockUnlock.results, first)
        assertEquals(first, e.runUnlock(7))
        assertEquals(first, e.unlockResults(7))
        assertTrue("other nodes are untouched", e.unlockResults(8).isEmpty())
    }

    @Test fun partialRunKeepsTheRest() = runBlocking {
        val e = engine()
        assertEquals(listOf("claude"), e.runUnlock(3, listOf("claude")).map { it.id })
        assertEquals(MockUnlock.catalog.map { it.id }, e.runUnlock(3).map { it.id })
        assertEquals(MockUnlock.catalog.map { it.id }, e.runUnlock(3, listOf("gemini")).map { it.id })
    }

    @Test fun liveMembersAreNotChecked() = runBlocking {
        try { engine().runUnlock(-5); fail("should throw") } catch (x: ZephyrException) { assertEquals(ErrorCode.NODE_NOT_FOUND, x.code) }
    }
}
