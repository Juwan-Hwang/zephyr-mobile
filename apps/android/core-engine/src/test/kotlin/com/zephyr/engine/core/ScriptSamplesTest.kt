package com.zephyr.engine.core

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

/** Contract §26.b: the raw body kept per subscription as the test-run sample. */
class ScriptSamplesTest {
    @get:Rule val tmp = TemporaryFolder()

    @Test fun writeReadReplaceDelete() {
        val dir = java.io.File(tmp.root, "script-samples")
        val s = ScriptSamples(dir)
        assertNull(s.read("a1"))
        s.write("a1", "proxies: []\n")
        assertEquals("proxies: []\n", s.read("a1"))
        s.write("a1", "proxies: [x]\n")
        assertEquals("proxies: [x]\n", s.read("a1"))
        assertTrue(dir.listFiles()!!.none { it.name.endsWith(".tmp") })
        s.delete("a1")
        assertNull(s.read("a1"))
    }

    @Test fun idsCannotEscapeTheFolder() {
        val dir = java.io.File(tmp.root, "script-samples")
        val s = ScriptSamples(dir)
        s.write("../../evil", "x")
        assertEquals("x", s.read("../../evil"))
        assertTrue(dir.listFiles()!!.all { it.parentFile == dir })
        assertTrue(java.io.File(tmp.root, "evil.yaml").exists().not())
    }
}
