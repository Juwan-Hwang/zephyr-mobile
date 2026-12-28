package com.zephyr.app.ui.subs

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.collectAsState
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalResources
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.zephyr.app.R
import com.zephyr.app.di.AppGraph
import com.zephyr.app.ui.common.BackTo
import com.zephyr.app.ui.common.PageScaffold
import com.zephyr.app.ui.common.UiText
import com.zephyr.app.ui.common.toPluralCount
import com.zephyr.app.ui.common.uiPlural
import com.zephyr.app.ui.common.uiText
import com.zephyr.design.components.ZCard
import com.zephyr.design.components.ZDivider
import com.zephyr.design.components.ZIconButton
import com.zephyr.design.components.ZIcons
import com.zephyr.design.components.ZListGroup
import com.zephyr.design.components.ZProgressBar
import com.zephyr.design.components.ZSectionHeader
import com.zephyr.design.components.ZSettingsRow
import com.zephyr.design.components.ZSheet
import com.zephyr.design.components.ZText
import com.zephyr.design.components.ZToggle
import com.zephyr.design.components.zPressable
import com.zephyr.design.format.ZFormat
import com.zephyr.design.theme.ZTheme
import com.zephyr.engine.Settings
import com.zephyr.engine.SubscriptionsSummary
import kotlinx.coroutines.launch

@Composable
fun SubscriptionsScreen(back: BackTo = BackTo.LIBRARY, onBack: () -> Unit, onImport: () -> Unit, onNotice: (UiText) -> Unit = {}) {
    val engine = AppGraph.engine
    val c = ZTheme.colors
    val subs by engine.subscriptions().collectAsState(emptyList())
    val settings by engine.settings().collectAsState(Settings())
    val summary by produceState(SubscriptionsSummary(0, 0), subs) { value = engine.subscriptionsSummary() }
    val scope = rememberCoroutineScope()
    val writeSettings = com.zephyr.app.ui.settings.rememberSettingsWriter()
    val clock = com.zephyr.app.ui.common.LocalNow.current
    // Ticks once a minute so "2 小时前" / "26 天后到期" stay true while the page is open (review L-P2-9).
    var busyId by remember { mutableStateOf<String?>(null) }
    var pendingDelete by remember { mutableStateOf<String?>(null) }
    var error by remember { mutableStateOf<String?>(null) }
    val now by androidx.compose.runtime.produceState(clock()) { while (true) { kotlinx.coroutines.delay(60_000); value = clock() } }
    var updating by remember { mutableStateOf(false) }
    val res = LocalResources.current
    // Audit U14 (iOS SubscriptionsModel.metered/others): the traffic card lists subscriptions with traffic info; the rest
    // fold into "其他 N 个 ›", which opens the full list. Mock data also counts its summary-only subscriptions there.
    val metered = subs.filter { it.totalBytes != null || it.remainingBytes != null }
    val unmetered = subs.filter { it.totalBytes == null && it.remainingBytes == null }
    var showAll by remember { mutableStateOf(false) }
    // Audit U2: "更新前显示更改" previews first and waits for 更新 on the review card.
    var review by remember { mutableStateOf<UpdateReview?>(null) }
    // Contract §18.b state.failed: a subscription whose last update from this page failed shows "失败" in its row
    // (red dot + text, in place of the expiry) until updating that subscription succeeds (iOS SubscriptionsModel.failedUpdates).
    var failedUpdates by remember { mutableStateOf(emptySet<String>()) }
    // Contract §26: override script per subscription (entry hidden when this build has no script engine).
    val scriptSupported = remember(engine) { engine.overrideScriptSupported() }
    var scriptSub by remember { mutableStateOf<com.zephyr.engine.Subscription?>(null) }
    var scriptBump by remember { mutableStateOf(0) }
    val scriptStatus by produceState(emptyMap<String, com.zephyr.engine.OverrideScriptRun>(), subs, scriptBump) {
        value = if (!scriptSupported) emptyMap()
        else subs.mapNotNull { s -> runCatching { engine.overrideScriptStatus(s.id) }.getOrNull()?.let { s.id to it } }.toMap()
    }
    val scriptSkipped = scriptStatus.filterValues { !it.ok }.keys
    fun updateOne(s: com.zephyr.engine.Subscription) = scope.launch {
        busyId = s.id
        runCatching { engine.updateSubscription(s.id) }
            .onSuccess { failedUpdates = failedUpdates - s.id }
            .onFailure { failedUpdates = failedUpdates + s.id; error = res.getString(R.string.subs_error_update, s.name) }
        busyId = null
    }
    // Contract §22.a: tapping a row makes it the active subscription (moved to the front; a running tunnel reloads).
    // The "当前" mark follows the engine's list; one switch at a time.
    val activeId = ActiveSubscription.activeId(subs)
    var activating by remember { mutableStateOf(false) }
    fun activate(s: com.zephyr.engine.Subscription) {
        if (activating || s.id == activeId) return
        scope.launch {
            activating = true
            val r = ActiveSubscription.activate(engine, subs, s)
            if (r is ActiveSubscription.Outcome.Failed) error = ActiveSubscription.errorText(r.code, s.name).resolve(res)
            activating = false
        }
    }
    fun requestUpdate(s: com.zephyr.engine.Subscription) {
        if (busyId != null || updating) return
        if (!settings.showChangesBeforeUpdate) { updateOne(s); return }
        scope.launch {
            busyId = s.id
            runCatching { engine.previewUpdate(s.id) }
                .onSuccess { review = UpdateReview.One(s, it) }
                .onFailure { error = res.getString(R.string.subs_error_update, s.name) }
            busyId = null
        }
    }
    fun runUpdateAll() = scope.launch {
        updating = true
        runCatching { engine.updateAll() }
            // updateAll() skips / swallows per-subscription failures and its diffs carry no id, so it does not clear
            // failure markers (CodeAnt #290); a successful single update does.
            .onSuccess { d -> onNotice(uiPlural(R.plurals.subs_updated_count, d.size)) }
            .onFailure { error = res.getString(R.string.subs_error_update_all) }
        updating = false
    }
    fun requestUpdateAll() {
        if (updating || busyId != null) return
        if (!settings.showChangesBeforeUpdate) { runUpdateAll(); return }
        scope.launch {
            updating = true
            val r = runCatching { previewAll(engine) }.getOrNull()
            updating = false
            if (r != null) review = r else error = res.getString(R.string.subs_error_update_all)
        }
    }

    Box(Modifier.fillMaxSize()) {
    PageScaffold(back, stringResource(R.string.common_subscriptions), onBack, trailing = { ZIconButton(ZIcons.Plus, stringResource(R.string.subs_add), onImport, tint = c.accentText) }) {
        Column(Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
            Row(Modifier.padding(horizontal = 22.dp), verticalAlignment = Alignment.Bottom) {
                ZText("${summary.count}", style = ZTheme.type.hero.copy(fontSize = ZTheme.type.hero.fontSize * 0.86f))
                Spacer(Modifier.width(8.dp))
                val unit = pluralStringResource(R.plurals.subs_total_unit, summary.count)
                ZText(unit + " · " + pluralStringResource(R.plurals.subs_update_every, settings.autoUpdateHours, settings.autoUpdateHours), Modifier.padding(bottom = 10.dp), style = ZTheme.type.body, color = c.text3)
            }
            Spacer(Modifier.height(16.dp))
            review?.let { r ->
                SubscriptionReviewCard(
                    r,
                    onConfirm = { review = null; when (r) { is UpdateReview.One -> updateOne(r.sub); is UpdateReview.All -> runUpdateAll() } },
                    onCancel = { review = null },
                    modifier = Modifier.padding(horizontal = 16.dp),
                )
                Spacer(Modifier.height(12.dp))
            }
            subs.firstOrNull { it.lastDiff != null }?.takeIf { review == null }?.let { s ->
                val d = s.lastDiff!!
                ZCard(Modifier.padding(horizontal = 16.dp), padding = 18.dp) {
                    Row {
                        ZText(stringResource(if (updating) R.string.subs_diff_updating else R.string.subs_diff_updated, s.name), Modifier.weight(1f), style = ZTheme.type.headline.copy(fontWeight = ZTheme.type.body.fontWeight))
                        s.updatedAt?.let { ZText(ZFormat.ago(res, it, now), style = ZTheme.type.footnote, color = c.text3) }
                    }
                    Spacer(Modifier.height(12.dp))
                    Row(horizontalArrangement = Arrangement.spacedBy(28.dp)) {
                        Delta("+" + ZFormat.grouped(d.addedNodes), stringResource(R.string.common_nodes), c.connectedText)
                        Delta("−" + ZFormat.grouped(d.removedNodes), stringResource(R.string.common_nodes), c.dangerText)
                        Delta(ZFormat.grouped(d.ruleChanges), stringResource(R.string.subs_rule_changes), c.text1)
                    }
                    Spacer(Modifier.height(14.dp)); ZDivider(inset = false); Spacer(Modifier.height(14.dp))
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Box(Modifier.size(7.dp).background(c.connected, CircleShape)); Spacer(Modifier.width(10.dp))
                        val kept = if (d.overridesKept) stringResource(R.string.subs_overrides_kept) else null
                        val retested = if (d.scenesRetested) stringResource(R.string.subs_scenes_retested) else null
                        ZText(listOfNotNull(kept, retested).joinToString(" · "), style = ZTheme.type.callout, color = c.text2)
                    }
                }
            }
            Spacer(Modifier.height(18.dp))
            ZSectionHeader(stringResource(R.string.subs_section_data), trailing = stringResource(R.string.subs_this_month))
            ZCard(Modifier.padding(horizontal = 16.dp)) {
                metered.forEachIndexed { i, s ->
                    if (i > 0) ZDivider(inset = false)
                    val soon = SubscriptionWarning.isWarning(s, now) // §16.e ④
                    val failed = s.id in failedUpdates
                    val expired = SubscriptionWarning.expired(s.expiresAt, now)
                    // §18.b: the row's state for TalkBack — failed / expired, otherwise "正常" (normal is unmarked on screen).
                    val stateText = stringResource(
                        when {
                            failed -> R.string.state_failed
                            expired -> R.string.state_expired
                            else -> R.string.state_ok
                        },
                    )
                    val armed = pendingDelete == s.id
                    SwipeActionsRow(
                        listOfNotNull(
                            if (scriptSupported) SwipeAction(stringResource(R.string.subs_swipe_script), c.surface4, onColor = c.text1) { scriptSub = s } else null,
                            SwipeAction(stringResource(if (busyId == s.id) R.string.subs_swipe_updating else R.string.subs_swipe_update), c.swipeUpdate, onColor = c.onSwipe) { requestUpdate(s) },
                            // Destructive: first tap arms and keeps the row open on "确认删除", second tap deletes
                            // (audit U15: arming used to close the row, hiding the confirmation). No engine undo.
                            SwipeAction(stringResource(if (armed) R.string.subs_swipe_confirm_delete else R.string.subs_swipe_delete), c.swipeDelete, keepOpen = !armed, onColor = c.onSwipe) {
                                if (!armed) pendingDelete = s.id
                                else scope.launch {
                                    pendingDelete = null
                                    runCatching { engine.deleteSubscription(s.id) }
                                        .onSuccess { onNotice(uiText(R.string.subs_deleted, s.name)) }
                                        .onFailure { error = res.getString(R.string.subs_error_delete, s.name) }
                                }
                            },
                        ),
                        resetKey = subs.size,
                        onClosed = { if (pendingDelete == s.id) pendingDelete = null },
                    ) {
                    val active = s.id == activeId
                    Row(
                        Modifier.fillMaxWidth()
                            .zPressable(row = true, role = Role.RadioButton) { activate(s) }
                            .semantics(mergeDescendants = true) { stateDescription = stateText; selected = active }
                            .padding(18.dp),
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Column(Modifier.weight(1f)) {
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                ZText(s.name, Modifier.weight(1f, fill = false), style = ZTheme.type.headline.copy(fontWeight = ZTheme.type.body.fontWeight))
                                if (active) { Spacer(Modifier.width(8.dp)); ActiveMark() }
                            }
                            // §9.1: the line stays t3; only the expiry date is amber-text, led by an amber dot (shape + colour).
                            val countText = pluralStringResource(R.plurals.common_node_count, s.nodeCount.toPluralCount(), ZFormat.grouped(s.nodeCount))
                            // §18.b: failed → red dot + "失败" (replaces the expiry); expired → red dot + "已过期"; ≤ 7 days → amber dot + date.
                            Row(verticalAlignment = Alignment.CenterVertically) {
                                ZText(countText + (if (failed || s.expiresAt != null) " · " else ""), style = ZTheme.type.footnote, color = c.text3, maxLines = 1)
                                if (failed) {
                                    Box(Modifier.size(6.dp).background(c.danger, CircleShape)); Spacer(Modifier.width(5.dp))
                                    ZText(stringResource(R.string.state_failed), style = ZTheme.type.footnote, color = c.dangerText, maxLines = 1)
                                } else s.expiresAt?.let { at ->
                                    if (soon) { Box(Modifier.size(6.dp).background(if (expired) c.danger else c.warning, CircleShape)); Spacer(Modifier.width(5.dp)) }
                                    ZText(ZFormat.expires(res, at, now, expired = stringResource(R.string.state_expired)), style = ZTheme.type.footnote, color = if (expired) c.dangerText else if (soon) c.warningText else c.text3, maxLines = 1)
                                }
                            }
                            // §26.b: the last update skipped this subscription's script (red dot + text; the rest updated).
                            if (s.id in scriptSkipped) Row(verticalAlignment = Alignment.CenterVertically) {
                                Box(Modifier.size(6.dp).background(c.danger, CircleShape)); Spacer(Modifier.width(5.dp))
                                ZText(stringResource(R.string.subs_script_skipped_short), style = ZTheme.type.footnote, color = c.dangerText, maxLines = 1)
                            }
                            Spacer(Modifier.height(10.dp))
                            val u = s.usedBytes; val t = s.totalBytes
                            ZProgressBar(if (u != null && t != null && t > 0) u.toFloat() / t else 0f, color = if (soon) c.warning else c.text3)
                        }
                        Spacer(Modifier.width(24.dp))
                        Column(horizontalAlignment = Alignment.End) {
                            ZText(s.remainingBytes?.let(ZFormat::bytesText) ?: "—", style = ZTheme.type.mono)
                            ZText(stringResource(R.string.subs_remaining), style = ZTheme.type.footnote, color = c.text3)
                        }
                    }
                    }
                }
                val listed = (summary.count - subs.size).coerceAtLeast(0)
                val others = unmetered.size + listed
                if (others > 0) {
                    if (metered.isNotEmpty()) ZDivider(inset = false)
                    val unlisted = if (listed > 0) (summary.totalNodes - subs.sumOf { it.nodeCount }).coerceAtLeast(0) else 0L
                    val otherNodes = unmetered.sumOf { it.nodeCount } + unlisted
                    ZSettingsRow(
                        pluralStringResource(R.plurals.subs_others, others, others),
                        subtitle = pluralStringResource(R.plurals.common_node_count, otherNodes.toPluralCount(), ZFormat.grouped(otherNodes)),
                        chevron = true, onClick = { showAll = true },
                    )
                }
            }
            error?.let { e ->
                LaunchedEffect(e) { kotlinx.coroutines.delay(4_000); error = null }
                ZText(e, Modifier.padding(horizontal = 22.dp, vertical = 8.dp), style = ZTheme.type.footnote, color = c.dangerText)
            }
            Spacer(Modifier.height(18.dp))
            ZSectionHeader(stringResource(R.string.subs_section_update))
            ZListGroup {
                // Review L-P2-9: "value ›" opens its options (same popup as Settings) instead of cycling on each tap.
                com.zephyr.app.ui.settings.ChoiceRow(
                    stringResource(R.string.subs_auto_update), options = com.zephyr.engine.SettingsCodec.AUTO_UPDATE_OPTIONS.map { it to pluralStringResource(R.plurals.subs_every_hours, it, it) }, selected = settings.autoUpdateHours,
                    // §16.c / §16.g ②: also re-times every subscription with its own interval > 0 (engine side).
                    onSelect = { h -> writeSettings { it.copy(autoUpdateHours = h) } },
                )
                ZDivider()
                ZSettingsRow(stringResource(R.string.subs_update_wifi_only), checked = settings.updateOnWifiOnly, onCheckedChange = { v -> writeSettings { it.copy(updateOnWifiOnly = v) } })
                ZDivider()
                ZSettingsRow(stringResource(R.string.subs_show_changes), checked = settings.showChangesBeforeUpdate, onCheckedChange = { v -> writeSettings { it.copy(showChangesBeforeUpdate = v) } })
                ZDivider()
                ZSettingsRow(stringResource(R.string.subs_update_all), onClick = { requestUpdateAll() }, value = if (updating) stringResource(R.string.common_updating) else null)
            }
            Spacer(Modifier.height(48.dp))
        }
    }
    AllSubscriptionsSheet(
        showAll, subs, now, activeId, onActivate = { activate(it) }, onDismiss = { showAll = false },
        onScript = if (scriptSupported) ({ scriptSub = it }) else null, scriptSkipped = scriptSkipped,
    )
    OverrideScriptSheet(
        scriptSub, scriptSub?.let { scriptStatus[it.id] }, onDismiss = { scriptSub = null },
        onChanged = { t -> scriptBump++; onNotice(t) },
    )
    }
}

/** "全部订阅" (audit U14, iOS SubscriptionsAllView): every subscription with its node count and expiry. */
@Composable
private fun androidx.compose.foundation.layout.BoxScope.AllSubscriptionsSheet(
    visible: Boolean,
    subs: List<com.zephyr.engine.Subscription>,
    now: Long,
    activeId: String?,
    onActivate: (com.zephyr.engine.Subscription) -> Unit,
    onDismiss: () -> Unit,
    /** §26: swipe → 脚本 on every row; null when this build has no script engine. */
    onScript: ((com.zephyr.engine.Subscription) -> Unit)? = null,
    scriptSkipped: Set<String> = emptySet(),
) {
    val c = ZTheme.colors
    val res = LocalResources.current
    ZSheet(visible, onDismiss, stringResource(R.string.subs_all_title)) {
        ZListGroup {
            subs.forEachIndexed { i, s ->
                if (i > 0) ZDivider()
                val active = s.id == activeId
                val row: @Composable () -> Unit = { ZSettingsRow(
                    s.name,
                    // §22.a: tap = make it the active subscription; the active one leads its line with "当前".
                    modifier = Modifier.semantics { selected = active },
                    onClick = { onActivate(s) },
                    subtitle = (if (active) stringResource(R.string.common_current) + " · " else "") + pluralStringResource(R.plurals.common_node_count, s.nodeCount.toPluralCount(), ZFormat.grouped(s.nodeCount)) +
                        (s.expiresAt?.let { " · " + ZFormat.expires(res, it, now, expired = stringResource(R.string.state_expired)) } ?: "") +
                        (if (s.id in scriptSkipped) " · " + stringResource(R.string.subs_script_skipped_short) else ""),
                    value = s.remainingBytes?.let(ZFormat::bytesText),
                ) }
                if (onScript == null) row()
                else SwipeActionsRow(
                    listOf(SwipeAction(stringResource(R.string.subs_swipe_script), c.surface4, onColor = c.text1) { onScript(s) }),
                    resetKey = subs.size, content = row,
                )
            }
        }
        val nodes = subs.sumOf { it.nodeCount }
        ZText(
            "${ZFormat.grouped(subs.size.toLong())} " + pluralStringResource(R.plurals.subs_total_unit, subs.size) + " · " +
                pluralStringResource(R.plurals.common_node_count, nodes.toPluralCount(), ZFormat.grouped(nodes)),
            Modifier.padding(horizontal = 22.dp, vertical = 12.dp), style = ZTheme.type.footnote, color = c.text3,
        )
    }
}

/** §22.a: the active subscription's mark (same accent "当前" as the scene sheet's current node). */
@Composable
private fun ActiveMark() {
    ZText(stringResource(R.string.common_current), style = ZTheme.type.footnote, color = ZTheme.colors.accentText, maxLines = 1)
}

@Composable
private fun Delta(v: String, label: String, color: androidx.compose.ui.graphics.Color) {
    Column {
        // Review L-P2-9: prototype .diff .rw b is 300 22px, not the 30sp number style.
        ZText(v, style = ZTheme.type.number.copy(fontSize = 22.sp, fontWeight = androidx.compose.ui.text.font.FontWeight.Light, lineHeight = 26.sp), color = color)
        ZText(label, style = ZTheme.type.footnote, color = ZTheme.colors.text3)
    }
}
