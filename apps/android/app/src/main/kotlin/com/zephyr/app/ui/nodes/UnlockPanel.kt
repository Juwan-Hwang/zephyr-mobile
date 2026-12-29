package com.zephyr.app.ui.nodes

import androidx.annotation.StringRes
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.width
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.Stable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.res.pluralStringResource
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.unit.dp
import com.zephyr.app.R
import com.zephyr.design.components.ZDivider
import com.zephyr.design.components.ZListGroup
import com.zephyr.design.components.ZSettingsRow
import com.zephyr.design.components.ZText
import com.zephyr.design.components.zPressable
import com.zephyr.design.theme.ZTheme
import com.zephyr.engine.UnlockCategory
import com.zephyr.engine.UnlockResult
import com.zephyr.engine.UnlockSpec
import com.zephyr.engine.UnlockVerdict
import com.zephyr.engine.ZephyrEngine
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch

/** Contract §24 unlock check: what the panel is doing. */
enum class UnlockPhase { IDLE, RUNNING, FAILED }

/**
 * One node's unlock check. The run belongs to the sheet: closing the sheet or opening another node stops it
 * (the runner can hold ~96 MB at worst, §24.b), and nothing is saved for a stopped run.
 */
@Stable
class UnlockState(private val engine: ZephyrEngine, private val nodeId: Long, private val scope: CoroutineScope) {
    var catalog by mutableStateOf<List<UnlockSpec>>(emptyList()); private set
    var results by mutableStateOf<List<UnlockResult>>(emptyList()); private set
    var phase by mutableStateOf(UnlockPhase.IDLE); private set
    private var job: Job? = null

    suspend fun load() {
        catalog = runCatching { engine.unlockCatalog() }.getOrDefault(emptyList())
        if (phase != UnlockPhase.RUNNING) results = runCatching { engine.unlockResults(nodeId) }.getOrDefault(emptyList())
    }

    fun run() {
        if (phase == UnlockPhase.RUNNING) return
        phase = UnlockPhase.RUNNING
        job = scope.launch {
            phase = try {
                results = engine.runUnlock(nodeId)
                UnlockPhase.IDLE
            } catch (e: CancellationException) {
                throw e
            } catch (_: Exception) {
                UnlockPhase.FAILED
            }
        }
    }

    fun stop() {
        job?.cancel(); job = null
        if (phase == UnlockPhase.RUNNING) phase = UnlockPhase.IDLE
    }
}

@Composable
fun rememberUnlockState(engine: ZephyrEngine, nodeId: Long): UnlockState {
    val scope = rememberCoroutineScope()
    val state = remember(engine, nodeId) { UnlockState(engine, nodeId, scope) }
    LaunchedEffect(state) { state.load() }
    DisposableEffect(state) { onDispose { state.stop() } }
    return state
}

/** Panel section of the node detail sheet (§24.d). Stateless so previews and Paparazzi feed it directly. */
@Composable
fun UnlockPanel(
    catalog: List<UnlockSpec>,
    results: List<UnlockResult>,
    phase: UnlockPhase,
    onRun: () -> Unit,
    onStop: () -> Unit,
    modifier: Modifier = Modifier,
    /** Rows opened at first (screenshots). */
    expanded: Set<String> = emptySet(),
) {
    val c = ZTheme.colors
    val running = phase == UnlockPhase.RUNNING
    Column(modifier.fillMaxWidth()) {
        ZText(
            stringResource(R.string.unlock_title),
            Modifier.padding(start = 22.dp, end = 22.dp, bottom = 6.dp).semantics { heading() },
            style = ZTheme.type.sectionLabel, color = c.text2,
        )
        // copy-3.0 §24 入口：标题跟桌面 unlockEntryIdle，副标题是状态或服务数（unlockEntryIdleHint）。
        // Android 不连接也能检测（ProbeListenerHost），所以没有「连接后可检测」状态。
        val subtitle = when {
            running -> stringResource(R.string.unlock_running)
            phase == UnlockPhase.FAILED -> stringResource(R.string.unlock_failed)
            catalog.isNotEmpty() -> pluralStringResource(R.plurals.unlock_entry_count, catalog.size, catalog.size)
            else -> null
        }
        ZListGroup {
            ZSettingsRow(
                stringResource(R.string.unlock_entry_title),
                subtitle = subtitle,
                trailing = {
                    val action = stringResource(
                        when {
                            running -> R.string.unlock_stop
                            results.isEmpty() -> R.string.unlock_run
                            else -> R.string.unlock_rerun
                        },
                    )
                    ZText(
                        action,
                        Modifier.defaultMinSize(minHeight = 48.dp).zPressable(onClick = if (running) onStop else onRun)
                            .padding(horizontal = 8.dp, vertical = 14.dp),
                        style = ZTheme.type.body, color = c.accentText,
                    )
                },
            )
        }
        Spacer(Modifier.height(8.dp))
        val rows = unlockRows(catalog, results)
        UnlockCategory.entries.forEach { cat ->
            val group = rows.filter { it.category == cat }
            if (group.isEmpty()) return@forEach
            ZText(
                stringResource(if (cat == UnlockCategory.AI) R.string.unlock_group_ai else R.string.unlock_group_streaming),
                Modifier.padding(start = 22.dp, end = 22.dp, top = 6.dp, bottom = 6.dp),
                style = ZTheme.type.caption, color = c.text3,
            )
            ZListGroup {
                group.forEachIndexed { i, row ->
                    if (i > 0) ZDivider()
                    UnlockRowView(row, running, startExpanded = row.id in expanded)
                }
            }
            Spacer(Modifier.height(8.dp))
        }
        if (phase != UnlockPhase.FAILED && results.any { it.verdict == UnlockVerdict.UNDETERMINED }) {
            // 桌面 unlockPendingExplain：待定不代表地区受限。
            ZText(
                stringResource(R.string.unlock_pending_note),
                Modifier.padding(start = 22.dp, end = 22.dp, bottom = 8.dp),
                style = ZTheme.type.footnote, color = c.text3,
            )
        }
    }
}

/** A catalogue entry with its result, if any. */
data class UnlockRow(val id: String, val name: String, val category: UnlockCategory, val result: UnlockResult?)

/** Catalogue order; results the catalogue no longer lists stay at the end (an older core's ids). */
fun unlockRows(catalog: List<UnlockSpec>, results: List<UnlockResult>): List<UnlockRow> {
    val byId = results.associateBy { it.id }
    val known = catalog.map { UnlockRow(it.id, it.name, it.category, byId[it.id]) }
    val ids = catalog.mapTo(HashSet()) { it.id }
    return known + results.filter { it.id !in ids }.map { UnlockRow(it.id, it.name, it.category, it) }
}

@Composable
private fun UnlockRowView(row: UnlockRow, running: Boolean, startExpanded: Boolean) {
    val c = ZTheme.colors
    val r = row.result
    val note = r?.noteKey?.let(::unlockNoteRes)
    val reason = r?.let(::unlockReasonRes)
    val hasDetails = r != null && (note != null || r.evidence.isNotEmpty() || (r.reason != null && reason == null))
    var open by rememberSaveable(row.id) { mutableStateOf(startExpanded) }
    val click = if (hasDetails && !running) {
        Modifier.zPressable(row = true, label = stringResource(if (open) R.string.unlock_hide_details else R.string.unlock_show_details)) { open = !open }
    } else Modifier
    Column(
        Modifier.fillMaxWidth().defaultMinSize(minHeight = 52.dp).then(click)
            .padding(horizontal = 20.dp, vertical = 12.dp)
            .alpha(if (running || r?.ruleStale == true) 0.55f else 1f),
        verticalArrangement = Arrangement.Center,
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            unlockLogoFor(row.id)?.let {
                UnlockLogoIcon(it)
                Spacer(Modifier.width(12.dp))
            }
            ZText(row.name, Modifier.weight(1f), style = ZTheme.type.body, color = c.text1, maxLines = 2)
            Spacer(Modifier.width(12.dp))
            val (label, color) = when {
                running -> "…" to c.text3
                r == null -> "—" to c.text4
                else -> stringResource(verdictRes(r.verdict)) + (r.region?.let { " · $it" } ?: "") to verdictColor(r.verdict)
            }
            ZText(label, style = ZTheme.type.body, color = color, maxLines = 1)
        }
        if (r != null && !running) {
            val parts = listOfNotNull(
                reason?.let { stringResource(it) },
                stringResource(R.string.unlock_inferred).takeIf { r.inferred },
                stringResource(R.string.unlock_rule_stale).takeIf { r.ruleStale },
            )
            if (parts.isNotEmpty()) ZText(parts.joinToString(" · "), Modifier.padding(top = 2.dp), style = ZTheme.type.footnote, color = c.text3)
            if (open && hasDetails) {
                Spacer(Modifier.height(8.dp))
                if (note != null) ZText(stringResource(note), Modifier.padding(bottom = 6.dp), style = ZTheme.type.footnote, color = c.text2)
                if (reason == null && r.reason != null) ZText(r.reason!!, Modifier.padding(bottom = 4.dp), style = ZTheme.type.monoSmall, color = c.text3)
                r.evidence.forEach { e ->
                    ZText("${e.request} → ${e.observed}", Modifier.padding(bottom = 4.dp), style = ZTheme.type.monoSmall, color = c.text3)
                }
            }
        }
    }
}

@StringRes
private fun verdictRes(v: UnlockVerdict) = when (v) {
    UnlockVerdict.AVAILABLE -> R.string.unlock_available
    UnlockVerdict.RESTRICTED -> R.string.unlock_restricted
    UnlockVerdict.PARTIAL -> R.string.unlock_partial
    UnlockVerdict.UNDETERMINED -> R.string.unlock_undetermined
}

@Composable
private fun verdictColor(v: UnlockVerdict): Color = when (v) {
    UnlockVerdict.AVAILABLE -> ZTheme.colors.connectedText
    UnlockVerdict.RESTRICTED -> ZTheme.colors.dangerText
    UnlockVerdict.PARTIAL -> ZTheme.colors.warningText
    UnlockVerdict.UNDETERMINED -> ZTheme.colors.text3
}

/**
 * Short label for the common reasons; null = show the raw reason only in the details. Restricted reasons are the
 * service's own codes and stay raw.
 */
@StringRes
fun unlockReasonRes(r: UnlockResult): Int? {
    val why = r.reason?.lowercase() ?: return null
    return when {
        why == "originals_only" -> R.string.unlock_reason_originals
        r.verdict != UnlockVerdict.UNDETERMINED -> null
        "timeout" in why || "timed out" in why -> R.string.unlock_reason_timeout
        why in BLOCKED || "challenge" in why -> R.string.unlock_reason_blocked
        why.startsWith("connect") || "connection" in why || "dns" in why -> R.string.unlock_reason_network
        else -> null
    }
}

private val BLOCKED = setOf("cf_challenge", "google_sorry", "waf")

/** §24.a noteKey → the desktop's `unlockNote_<key>` text, same key. Unknown keys (newer core) show nothing. */
@StringRes
fun unlockNoteRes(key: String): Int? = when (key) {
    "codex_inherits_api" -> R.string.unlock_note_codex_inherits_api
    "ios_datacenter" -> R.string.unlock_note_ios_datacenter
    "api_outside_list_ban" -> R.string.unlock_note_api_outside_list_ban
    "api_outside_list" -> R.string.unlock_note_api_outside_list
    "claude_code_install" -> R.string.unlock_note_claude_code_install
    "gemini_google_country" -> R.string.unlock_note_gemini_google_country
    "gemini_api_no_key" -> R.string.unlock_note_gemini_api_no_key
    "antigravity_account" -> R.string.unlock_note_antigravity_account
    "github_trade" -> R.string.unlock_note_github_trade
    "xai_refusal" -> R.string.unlock_note_xai_refusal
    "grok_inferred" -> R.string.unlock_note_grok_inferred
    "cursor_vendors" -> R.string.unlock_note_cursor_vendors
    "tiktok_store" -> R.string.unlock_note_tiktok_store
    else -> null
}
