package com.zephyr.app.ui.nodes

import com.zephyr.app.R
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import kotlin.math.pow

/** copy-3.0 §24 service logos: id → drawable mapping, letter fallback, fallback contrast, drift against the contract. */
class UnlockLogoTest {
    @Test fun pairedLogosFollowTheTheme() {
        val gpt = unlockLogoFor("chatgpt")!!
        assertEquals(UnlockLogoFit.GLYPH, gpt.fit)
        assertEquals(R.drawable.unlock_logo_chatgpt_light, gpt.drawable(dark = false))
        assertEquals(R.drawable.unlock_logo_chatgpt_dark, gpt.drawable(dark = true))
        val codex = unlockLogoFor("codex")!!
        assertEquals("Codex uses the OpenAI Blossom", R.drawable.unlock_logo_openai_dark, codex.drawable(dark = true))
        assertEquals(UnlockLogoFit.PADDED, codex.fit)
        assertEquals(UnlockLogoFit.WIDE, unlockLogoFor("anthropic_api")!!.fit)
    }

    @Test fun singleArtworkIsTheSameInBothThemes() {
        val claude = unlockLogoFor("claude")!!
        assertEquals(R.drawable.unlock_logo_claude, claude.drawable(dark = false))
        assertEquals(claude.drawable(dark = false), claude.drawable(dark = true))
    }

    @Test fun unconvertibleAndPngLogosFallBackToTheLetter() {
        // gemini: embedded JPEG; antigravity: mask + blur; netflix: skewed radial gradient (must not be flattened).
        // The rest ship as PNG only, which this app does not bundle.
        for (id in listOf("gemini", "antigravity", "netflix", "gemini_api", "copilot", "claude_code", "disney", "prime_video", "bahamut", "viu")) {
            val logo = unlockLogoFor(id)!!
            assertEquals(id, UnlockLogoFit.MARK, logo.fit)
            assertEquals(id, 0, logo.drawable(dark = false))
            assertEquals(id, 0, logo.drawable(dark = true))
        }
        assertEquals("N", unlockLogoFor("netflix")!!.mark)
        assertEquals(355, unlockLogoFor("netflix")!!.hue)
    }

    @Test fun unknownServiceHasNoLogo() = assertNull(unlockLogoFor("brand_new_check"))

    @Test fun fallbackTileKeepsWhiteTextReadable() {
        for (h in 0 until 360) {
            val c = unlockLogoFallbackColor(h)
            val ratio = 1.05 / (luminance(c.red, c.green, c.blue) + 0.05)
            assertTrue("hue $h contrast $ratio", ratio >= 4.5)
        }
        assertEquals(unlockLogoFallbackColor(0), unlockLogoFallbackColor(360))
        assertNotEquals(unlockLogoFallbackColor(22), unlockLogoFallbackColor(220))
    }

    @Test fun generatedMapMatchesTheContract() {
        val dir = File(System.getProperty("zephyr.unlockLogos") ?: "../../../contract/unlock-logos")
        val services = Json.parseToJsonElement(File(dir, "services.json").readText()).jsonObject.getValue("services").jsonArray
        assertEquals("regenerate with apps/android/scripts/gen_unlock_logos.py", services.size, UNLOCK_LOGOS.size)
        for (s in services) {
            val o = s.jsonObject
            val id = o.getValue("id").jsonPrimitive.content
            val logo = UNLOCK_LOGOS[id] ?: error("$id missing: regenerate with apps/android/scripts/gen_unlock_logos.py")
            assertEquals(id, o.getValue("mark").jsonPrimitive.content, logo.mark)
            assertEquals(id, o.getValue("hue").jsonPrimitive.int, logo.hue)
            val l = o["logo"]?.jsonObject ?: continue
            if (logo.fit != UnlockLogoFit.MARK) {
                assertEquals(id, l.getValue("fit").jsonPrimitive.content.uppercase(), logo.fit.name)
                assertTrue(id, l.getValue("light").jsonPrimitive.content.endsWith(".svg"))
            }
        }
    }

    private fun luminance(r: Float, g: Float, b: Float): Double {
        fun lin(v: Float) = if (v <= 0.03928f) v / 12.92 else ((v + 0.055) / 1.055).pow(2.4)
        return 0.2126 * lin(r) + 0.7152 * lin(g) + 0.0722 * lin(b)
    }
}
