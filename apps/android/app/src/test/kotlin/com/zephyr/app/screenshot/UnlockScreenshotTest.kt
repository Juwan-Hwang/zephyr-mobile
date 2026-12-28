package com.zephyr.app.screenshot

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.padding
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import app.cash.paparazzi.DeviceConfig
import app.cash.paparazzi.Paparazzi
import com.android.resources.NightMode
import com.zephyr.app.ui.nodes.UnlockPanel
import com.zephyr.app.ui.nodes.UnlockPhase
import com.zephyr.design.theme.ZTheme
import com.zephyr.design.theme.ZephyrTheme
import com.zephyr.engine.mock.MockUnlock
import org.junit.Rule
import org.junit.Test
import org.junit.runner.RunWith
import org.junit.runners.Parameterized

/**
 * Contract §24 node-detail 解锁检测 panel over the desktop's shared sample ([MockUnlock]): verdict text + colour,
 * 推断 / 规则可能已过期, an opened row with its note and evidence; running and failed states.
 */
@RunWith(Parameterized::class)
class UnlockScreenshotTest(private val dark: Boolean) {
    @get:Rule
    val paparazzi = Paparazzi(
        deviceConfig = DeviceConfig.PIXEL_9.copy(nightMode = if (dark) NightMode.NIGHT else NightMode.NOTNIGHT, locale = "zh"),
        maxPercentDifference = 0.1,
    )

    private fun shot(phase: UnlockPhase, withResults: Boolean, expanded: Set<String> = emptySet()) = paparazzi.snapshot {
        ZephyrTheme(dark = dark) {
            Column(Modifier.fillMaxSize().background(ZTheme.colors.bg).padding(top = 24.dp)) {
                UnlockPanel(
                    MockUnlock.catalog, if (withResults) MockUnlock.results else emptyList(), phase,
                    onRun = {}, onStop = {}, expanded = expanded,
                )
            }
        }
    }

    @Test fun results() = shot(UnlockPhase.IDLE, withResults = true, expanded = setOf("codex", "claude"))
    @Test fun running() = shot(UnlockPhase.RUNNING, withResults = true)
    @Test fun failed() = shot(UnlockPhase.FAILED, withResults = false)

    companion object {
        @JvmStatic @Parameterized.Parameters(name = "dark={0}")
        fun params() = listOf(arrayOf<Any>(true), arrayOf<Any>(false))
    }
}
