package com.zephyr.app.ui.subs

import androidx.annotation.StringRes
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.input.KeyboardCapitalization
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.style.TextDirection
import androidx.compose.ui.unit.dp
import com.zephyr.app.R
import com.zephyr.app.di.AppGraph
import com.zephyr.app.ui.common.UiText
import com.zephyr.app.ui.common.uiText
import com.zephyr.design.components.ZButton
import com.zephyr.design.components.ZButtonKind
import com.zephyr.design.components.ZSheet
import com.zephyr.design.components.ZText
import com.zephyr.design.theme.ZTheme
import com.zephyr.engine.ErrorCode
import com.zephyr.engine.OverrideScriptErrorKind
import com.zephyr.engine.OverrideScriptRun
import com.zephyr.engine.Subscription
import com.zephyr.engine.ZephyrException
import kotlinx.coroutines.launch

/**
 * Contract §26: one subscription's override script. A monospaced editor; 保存 = `setOverrideScript` (empty = clear).
 * A failing script changes nothing: the sheet stays open with the text and says which kind of error it was
 * (`override_invalid` kinds, localised here; the engine's own text only goes to the log). When the last update
 * skipped the script (`overrideScriptStatus.ok == false`) the sheet leads with that, in red, and the script's
 * latest warning / error log lines.
 */
@Composable
internal fun BoxScope.OverrideScriptSheet(
    sub: Subscription?,
    status: OverrideScriptRun?,
    onDismiss: () -> Unit,
    onChanged: (UiText) -> Unit,
) {
    val engine = AppGraph.engine
    val c = ZTheme.colors
    val scope = rememberCoroutineScope()
    // Keep the last subscription while the sheet animates out.
    var last by remember { mutableStateOf<Subscription?>(null) }
    LaunchedEffect(sub) { if (sub != null) last = sub }
    val shown = sub ?: last
    var text by remember { mutableStateOf("") }
    var original by remember { mutableStateOf("") }
    var loaded by remember { mutableStateOf(false) }
    var busy by remember { mutableStateOf(false) }
    var error by remember { mutableStateOf<UiText?>(null) }
    LaunchedEffect(sub?.id) {
        val id = sub?.id ?: return@LaunchedEffect
        loaded = false; error = null
        val src = runCatching { engine.overrideScript(id) }.getOrNull().orEmpty()
        text = src; original = src; loaded = true
    }
    fun save(source: String) {
        val id = shown?.id ?: return
        if (busy) return
        busy = true; error = null
        scope.launch {
            runCatching { engine.setOverrideScript(id, source) }
                .onSuccess {
                    original = source
                    onChanged(uiText(if (source.isBlank()) R.string.subs_script_cleared else R.string.subs_script_saved))
                    onDismiss()
                }
                .onFailure { e ->
                    android.util.Log.w("Zephyr", "setOverrideScript failed: ${e.message}")
                    error = saveErrorText(e)
                }
            busy = false
        }
    }
    val dirty = loaded && text != original
    val res = androidx.compose.ui.platform.LocalResources.current

    ZSheet(
        sub != null, onDismiss, stringResource(R.string.subs_script_title),
        trailing = stringResource(R.string.common_cancel),
        action = stringResource(R.string.subs_script_save),
        onAction = if (dirty && !busy) ({ save(text) }) else null,
    ) {
        Column(Modifier.padding(horizontal = 16.dp)) {
            shown?.let { ZText(it.name, Modifier.padding(horizontal = 6.dp), style = ZTheme.type.footnote, color = c.text3, maxLines = 1) }
            Spacer(Modifier.height(10.dp))
            if (status != null && !status.ok) {
                SkippedCard(status)
                Spacer(Modifier.height(12.dp))
            }
            // Code reads left to right in every locale (RTL layouts included).
            androidx.compose.runtime.CompositionLocalProvider(LocalLayoutDirection provides androidx.compose.ui.unit.LayoutDirection.Ltr) {
                val hint = stringResource(R.string.subs_script_title)
                Box(
                    Modifier.fillMaxWidth().heightIn(min = 240.dp).clip(ZTheme.shapes.surface).background(c.surface2).padding(14.dp),
                ) {
                    val style = ZTheme.type.monoSmall.copy(color = c.text1, textDirection = TextDirection.Ltr)
                    if (text.isEmpty()) ZText(PLACEHOLDER, Modifier.clearAndSetSemantics {}, style = style, color = c.text3)
                    BasicTextField(
                        value = text,
                        onValueChange = { text = it; error = null },
                        enabled = loaded && !busy,
                        textStyle = style,
                        cursorBrush = SolidColor(c.accent),
                        keyboardOptions = KeyboardOptions(
                            capitalization = KeyboardCapitalization.None, autoCorrectEnabled = false, keyboardType = KeyboardType.Ascii,
                        ),
                        modifier = Modifier.fillMaxWidth().heightIn(min = 212.dp).semantics { contentDescription = hint },
                    )
                }
            }
            error?.let { e ->
                ZText(e.resolve(res), Modifier.padding(horizontal = 6.dp, vertical = 10.dp), style = ZTheme.type.footnote, color = c.dangerText)
            }
            ZText(stringResource(R.string.subs_script_hint), Modifier.padding(horizontal = 6.dp, vertical = 10.dp), style = ZTheme.type.footnote, color = c.text3)
            if (original.isNotEmpty()) {
                ZButton(stringResource(R.string.subs_script_clear), { save("") }, Modifier.fillMaxWidth(), kind = ZButtonKind.Danger, enabled = !busy)
            }
        }
    }
}

/** §26.b: the last update skipped the script; the rest updated. Kind + the script's own latest warn / error lines. */
@Composable
private fun SkippedCard(status: OverrideScriptRun) {
    val c = ZTheme.colors
    Column(Modifier.fillMaxWidth().clip(ZTheme.shapes.surface).background(c.danger.copy(alpha = 0.10f)).padding(14.dp)) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Box(Modifier.size(7.dp).background(c.danger, CircleShape)); Spacer(Modifier.width(8.dp))
            ZText(stringResource(R.string.subs_script_skipped), style = ZTheme.type.callout, color = c.dangerText)
        }
        status.error?.let { k ->
            Spacer(Modifier.height(4.dp))
            ZText(stringResource(kindText(k)), style = ZTheme.type.footnote, color = c.text2)
        }
        val lines = status.logs.filter { it.level == "error" || it.level == "warn" }.takeLast(LOG_LINES)
        if (lines.isNotEmpty()) {
            Spacer(Modifier.height(8.dp))
            ZText(stringResource(R.string.subs_script_last_error), style = ZTheme.type.footnote, color = c.text3)
            lines.forEach { l -> ZText(l.message, style = ZTheme.type.monoSmall, color = c.text2, maxLines = 3) }
        }
    }
}

/** What the save failure says: the script's error kind, `未能应用更改` for a failed reload, otherwise a plain failure. */
internal fun saveErrorText(e: Throwable): UiText {
    val z = e as? ZephyrException
    return when (z?.code) {
        ErrorCode.OVERRIDE_INVALID -> OverrideScriptErrorKind.fromMessage(z.error.message)
            ?.let { uiText(R.string.subs_script_save_failed_reason, uiText(kindText(it))) }
            ?: uiText(R.string.subs_script_save_failed)
        ErrorCode.CORE_CRASHED -> uiText(R.string.local_proxy_apply_failed)
        else -> uiText(R.string.subs_script_save_failed)
    }
}

@StringRes
internal fun kindText(k: OverrideScriptErrorKind): Int = when (k) {
    OverrideScriptErrorKind.SYNTAX -> R.string.subs_script_err_syntax
    OverrideScriptErrorKind.RUNTIME -> R.string.subs_script_err_runtime
    OverrideScriptErrorKind.TIMEOUT -> R.string.subs_script_err_timeout
    OverrideScriptErrorKind.MEMORY -> R.string.subs_script_err_memory
    OverrideScriptErrorKind.BAD_RETURN -> R.string.subs_script_err_bad_return
    OverrideScriptErrorKind.REJECTED -> R.string.subs_script_err_rejected
    OverrideScriptErrorKind.TOO_LARGE -> R.string.subs_script_err_too_large
    OverrideScriptErrorKind.INVALID_OUTPUT -> R.string.subs_script_err_invalid_output
    OverrideScriptErrorKind.UNSUPPORTED -> R.string.subs_script_err_unsupported
}

private const val LOG_LINES = 5
private const val PLACEHOLDER = "function main(config) {\n  return config\n}"
