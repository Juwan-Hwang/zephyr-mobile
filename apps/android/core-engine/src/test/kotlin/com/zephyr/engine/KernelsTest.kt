package com.zephyr.engine

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/** Contract §27.a / §27.b: kernel setting, availability and the mihomo fallback. */
class KernelsTest {
    private val both = listOf(KernelKind.MIHOMO, KernelKind.SINGBOX)
    private val mihomoOnly = listOf(KernelKind.MIHOMO)

    @Test fun defaultIsMihomo() {
        assertEquals(KernelKind.MIHOMO, Settings().kernel)
        assertEquals(KernelKind.MIHOMO, SettingsCodec.decode("{}").kernel)
    }

    @Test fun singboxNeedsLibraryAndRenderer() {
        assertEquals(mihomoOnly, Kernels.available(singboxLinked = false, singboxRenderer = false))
        assertEquals(mihomoOnly, Kernels.available(singboxLinked = true, singboxRenderer = false)) // §27.e transition
        assertEquals(mihomoOnly, Kernels.available(singboxLinked = false, singboxRenderer = true)) // default build: zs_* stubs
        assertEquals(both, Kernels.available(singboxLinked = true, singboxRenderer = true))
    }

    @Test fun unavailableSelectionRunsAsMihomoAndIsKept() {
        val stored = SettingsCodec.decode("""{"kernel":"singbox","accent":"green"}""")
        assertEquals(KernelKind.SINGBOX, stored.kernel)
        assertEquals(KernelKind.MIHOMO, Kernels.effective(stored.kernel, mihomoOnly))
        assertTrue(Kernels.fellBack(stored.kernel, mihomoOnly))
        assertEquals(KernelKind.SINGBOX, Kernels.effective(stored.kernel, both))
        assertFalse(Kernels.fellBack(stored.kernel, both))
        // Saved again (another setting changed): the choice survives.
        assertEquals(KernelKind.SINGBOX, SettingsCodec.decode(SettingsCodec.encode(stored.copy(accent = Accent.PINK))).kernel)
    }

    @Test fun desktopSpellingAndUnknownValues() {
        assertEquals(KernelKind.SINGBOX, SettingsCodec.decode("""{"kernel":"sing-box"}""").kernel)
        val unknown = SettingsCodec.decode("""{"kernel":"xray","accent":"green"}""")
        assertEquals(KernelKind.MIHOMO, unknown.kernel) // only this field falls back (§16.c E42)
        assertEquals(Accent.GREEN, unknown.accent)
        assertEquals(KernelKind.MIHOMO, SettingsCodec.decode("""{"kernel":3}""").kernel)
    }

    @Test fun serializedNames() {
        assertTrue(SettingsCodec.encode(Settings(kernel = KernelKind.SINGBOX)).contains("\"kernel\":\"singbox\""))
        assertFalse(SettingsCodec.encode(Settings()).contains("kernel")) // default not stored
    }
}
