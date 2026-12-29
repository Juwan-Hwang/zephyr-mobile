package com.zephyr.app.ui.home

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.asPaddingValues
import androidx.compose.foundation.layout.navigationBars
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.statusBars
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.windowInsetsTopHeight
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import androidx.compose.ui.graphics.luminance
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import com.zephyr.app.R
import com.zephyr.design.components.ZIconButton
import com.zephyr.design.components.ZIcons
import com.zephyr.design.components.ZSectionHeader
import com.zephyr.design.components.ZSparkline
import com.zephyr.design.components.ZSurface
import com.zephyr.design.components.ZSurfaceStyle
import com.zephyr.design.components.ZText
import com.zephyr.design.components.ZToast
import com.zephyr.design.components.ZTrafficStat
import com.zephyr.design.components.ZIcon
import com.zephyr.design.components.zPressable
import com.zephyr.design.format.ZFormat
import com.zephyr.design.theme.ZAnim
import com.zephyr.design.theme.ZTheme
import com.zephyr.engine.ConnectionStatus
import com.zephyr.engine.ProxyMode
import com.zephyr.engine.Scene

data class HomeActions(
    val onToggle: (Boolean) -> Unit,
    val onSettings: () -> Unit,
    val onLibrary: () -> Unit,
    val onCommand: () -> Unit,
    val onToday: () -> Unit,
    val onSubscriptions: () -> Unit,
    val onScene: (Scene) -> Unit,
    val onActivity: () -> Unit = {},
)

@Composable
fun HomeScreen(vm: HomeViewModel, actions: HomeActions) {
    val conn by vm.connection.collectAsStateWithLifecycle()
    val scenes by vm.scenes.collectAsStateWithLifecycle()
    val subs by vm.subscriptions.collectAsStateWithLifecycle()
    val ui by vm.ui.collectAsStateWithLifecycle()
    val retesting by vm.retesting.collectAsStateWithLifecycle()
    val scan by vm.scan.collectAsStateWithLifecycle()
    val live = vm.live.collectAsStateWithLifecycle()
    val profileNodes by vm.profileNodes.collectAsStateWithLifecycle()
    val picker by vm.picker.ui.collectAsStateWithLifecycle()
    val p = vm.picker
    HomeContent(
        conn, scenes, subs, ui, { live.value }, actions,
        HomeCallbacks({ vm.setMode(it) }, { s, n -> vm.pick(s, n) }, { vm.confirmPending() }, { vm.cancelPending() }, { vm.undo() }, prefetchSlots = { vm.prefetchSlots(it) }, prefetchFunnel = { vm.prefetchFunnel(it) }, redact = vm::redactDiagnostic, useMihomo = { vm.useMihomo { actions.onToggle(true) } }),
        retesting, scan, profileNodes,
        picker = picker,
        pickerCb = PickerCallbacks(p::open, p::close, p::pick, p::test, p::chooseGroup, p::setQuery, p::setSort),
    )
}

/** Home's node row and sheet ([NodePicker]). */
data class PickerCallbacks(
    val open: () -> Unit = {},
    val close: () -> Unit = {},
    val pick: (com.zephyr.engine.NodeSummary) -> Unit = {},
    val test: () -> Unit = {},
    val group: (String) -> Unit = {},
    val query: (String) -> Unit = {},
    val sort: (com.zephyr.app.ui.common.NodeSort) -> Unit = {},
)

/** VM-side callbacks, split out so screenshot tests can render [HomeContent] from plain data. */
data class HomeCallbacks(
    val setMode: (ProxyMode) -> Unit,
    val pick: (Scene, com.zephyr.engine.NodeSummary) -> Unit,
    val confirm: () -> Unit,
    val cancel: () -> Unit,
    val undo: () -> Unit,
    val prefetchSlots: (Scene) -> Unit = {},
    val prefetchFunnel: (Scene) -> Unit = {},
    /** Contract §22.b: redaction for Home's 错误详情 (engine → core `redactDiagnostic`). */
    val redact: (String) -> String = com.zephyr.engine.Diagnostics::fallbackRedact,
    /** Contract §27.e ②: "改用 mihomo 连接". */
    val useMihomo: () -> Unit = {},
)

@Composable
fun HomeContent(
    conn: com.zephyr.engine.ConnectionState,
    scenes: List<Scene>,
    subs: List<com.zephyr.engine.Subscription>,
    ui: HomeUi,
    /** Read inside the status/traffic rows only, so 1 Hz updates recompose those two rows and nothing else. */
    live: () -> HomeLive,
    actions: HomeActions,
    cb: HomeCallbacks,
    /** Prototype 10 (scan): scenes being re-tested and the pool scan's progress. */
    retesting: Set<String> = emptySet(),
    scan: com.zephyr.engine.ScanProgress? = null,
    /** Issue #1: nodes in the imported profiles (rows with no exit yet show this instead of "0 个可用"). */
    profileNodes: Long = subs.sumOf { it.nodeCount },
    /** #208: the 「节点」 row under the status (and its sheet when open). */
    picker: NodePickerUi = NodePickerUi(mode = conn.mode),
    pickerCb: PickerCallbacks = PickerCallbacks(),
) {
    val c = ZTheme.colors
    val connected = conn.status == ConnectionStatus.CONNECTED
    val list = rememberLazyListState()

    Box(Modifier.fillMaxSize().background(c.bg)) {
        LazyColumn(state = list, // Review A-P2-5: clear the command bar plus the 3-button nav bar.
            contentPadding = PaddingValues(bottom = 120.dp + WindowInsets.navigationBars.asPaddingValues().calculateBottomPadding()), modifier = Modifier.fillMaxSize()) {
            item("inset") { Spacer(Modifier.windowInsetsTopHeight(WindowInsets.statusBars).padding(top = 8.dp)) }
            item("top") { Spacer(Modifier.height(12.dp)); HomeTopBar(conn.status, actions.onSettings) }
            item("status") {
                Spacer(Modifier.height(24.dp))
                HomeStatus(conn, live().now, scenes.size, actions.onToggle, cb.setMode, cb.redact, cb.useMihomo)
            }
            // #208: choosing a node is the most common action, so it sits right under the mode, connected or not.
            if (subs.isNotEmpty() && conn.mode != ProxyMode.DIRECT) item("node") {
                Spacer(Modifier.height(20.dp))
                HomeNodeRow(picker, pickerCb.open)
            }
            item("traffic") {
                AnimatedVisibility(connected, enter = expandVertically(ZAnim.slow()) + fadeIn(ZAnim.slow()), exit = shrinkVertically(ZAnim.standard()) + fadeOut(ZAnim.micro())) {
                    // Review H-P2-3: the whole wind block (numbers + curve) opens recent connections, like prototype `.wind`.
                    Column {
                        val l = live()
                        Spacer(Modifier.height(36.dp))
                        Column(Modifier.zPressable(label = stringResource(R.string.activity_title), onClick = actions.onActivity)) {
                            ZTrafficStat(l.traffic.downBps, l.traffic.upBps, Modifier.padding(horizontal = 22.dp))
                            ZSparkline(l.spark, Modifier.fillMaxWidth().height(72.dp), description = stringResource(R.string.home_spark_a11y), panMillis = 120, headDot = true, capacity = HomeViewModel.SPARK_POINTS)
                        }
                    }
                }
                // Review H-P2-2: idle keeps the wind's dotted baseline (prototype 969: 3px, dash 2/8, at 94% of 150).
                if (!connected) {
                    val idle = if (c.bg.luminance() > 0.5f) androidx.compose.ui.graphics.Color.Black.copy(alpha = 0.15f) else androidx.compose.ui.graphics.Color.White.copy(alpha = 0.12f)
                    androidx.compose.foundation.Canvas(Modifier.fillMaxWidth().height(150.dp).clearAndSetSemantics {}) {
                        val y = size.height * 0.94f
                        drawLine(idle, androidx.compose.ui.geometry.Offset(0f, y), androidx.compose.ui.geometry.Offset(size.width, y), strokeWidth = 3.dp.toPx(),
                            cap = androidx.compose.ui.graphics.StrokeCap.Round,
                            pathEffect = androidx.compose.ui.graphics.PathEffect.dashPathEffect(floatArrayOf(2.dp.toPx(), 8.dp.toPx())))
                    }
                }
            }
            item("scenes-h") {
                Spacer(Modifier.height(28.dp))
                val tested = scenes.mapNotNull { it.testedAt }.maxOrNull()
                val res = LocalResources.current
                ZSectionHeader(
                    stringResource(R.string.common_scenes),
                    trailing = when {
                        conn.mode == ProxyMode.GLOBAL -> null
                        scan != null -> stringResource(R.string.home_scan_progress, scan.done, scan.total)
                        retesting.isNotEmpty() -> stringResource(R.string.home_scan_running)
                        else -> tested?.let { stringResource(R.string.home_scenes_tested, ZFormat.ago(res, it, ui.now, inline = true)) }
                    },
                )
            }
            item("scenes") {
                if (conn.mode == ProxyMode.GLOBAL) {
                    GlobalModeCard(ui.globalNode, onUseRule = { cb.setMode(ProxyMode.RULE) }, onChangeNode = pickerCb.open)
                } else {
                    SceneCard(scenes, ui.pending, ui.slots, retesting, scan, cb.pick, cb.prefetchSlots, { cb.confirm() }, cb.cancel, actions.onScene, funnels = ui.funnels, onFunnel = cb.prefetchFunnel, profileNodes = profileNodes)
                }
            }
            item("subs-h") {
                Spacer(Modifier.height(28.dp))
                ZSectionHeader(stringResource(R.string.common_subscriptions), trailing = ui.usage?.let { stringResource(R.string.home_today_usage, ZFormat.bytesText(it.todayBytes)) }, onTrailing = actions.onToday)
            }
            item("subs") { SubscriptionsCard(subs, ui.now, actions.onSubscriptions) }
        }

        // Fade content under the bottom bar, then the floating command bar (prototype `.dock`).
        Box(
            Modifier.align(Alignment.BottomCenter).fillMaxWidth().height(140.dp)
                .background(Brush.verticalGradient(listOf(c.bg.copy(alpha = 0f), c.bg.copy(alpha = 0.92f), c.bg))),
        )
        Row(Modifier.align(Alignment.BottomCenter).navigationBarsPadding().padding(horizontal = 12.dp, vertical = 10.dp), verticalAlignment = Alignment.CenterVertically) {
            ZSurface(Modifier.weight(1f).height(52.dp).zPressable(label = stringResource(R.string.command_placeholder), onClick = actions.onCommand), style = ZSurfaceStyle.Glass, shape = ZTheme.shapes.pill) {
                Row(Modifier.fillMaxSize().padding(horizontal = 20.dp), verticalAlignment = Alignment.CenterVertically) {
                    ZIcon(ZIcons.Search, tint = c.text2, size = 20.dp)
                    Spacer(Modifier.width(12.dp))
                    ZText(stringResource(R.string.command_placeholder), style = ZTheme.type.body, color = c.text3)
                }
            }
            Spacer(Modifier.width(10.dp))
            ZIconButton(ZIcons.Grid, stringResource(R.string.common_library), actions.onLibrary, filled = true, size = 52.dp)
        }
        NodePickerSheet(picker, pickerCb.close, pickerCb.pick, pickerCb.test, pickerCb.group, pickerCb.query, pickerCb.sort)
    }
}
