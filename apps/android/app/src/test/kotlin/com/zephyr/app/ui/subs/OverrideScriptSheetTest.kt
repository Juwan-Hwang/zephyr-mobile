package com.zephyr.app.ui.subs

import com.zephyr.app.R
import com.zephyr.app.ui.common.UiText
import com.zephyr.engine.ErrorCode
import com.zephyr.engine.OverrideScriptErrorKind
import com.zephyr.engine.ZephyrException
import com.zephyr.engine.mock.MockEngine
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test

/** Contract §26: what a failed save says (kind localised, never the engine text); the demo engine hides the entry. */
class OverrideScriptSheetTest {
    @Test fun overrideInvalidNamesItsKind() {
        val t = saveErrorText(ZephyrException(ErrorCode.OVERRIDE_INVALID, "v1=override_invalid: syntax: Unexpected token )"))
        assertEquals(UiText.Res(R.string.subs_script_save_failed_reason, listOf(UiText.Res(R.string.subs_script_err_syntax))), t)
    }

    @Test fun unknownKindAndOtherErrorsArePlain() {
        assertEquals(UiText.Res(R.string.subs_script_save_failed), saveErrorText(ZephyrException(ErrorCode.OVERRIDE_INVALID, "override_invalid")))
        assertEquals(UiText.Res(R.string.subs_script_save_failed), saveErrorText(ZephyrException(ErrorCode.SUBSCRIPTION_NOT_FOUND, "x")))
        assertEquals(UiText.Res(R.string.subs_script_save_failed), saveErrorText(IllegalStateException("x")))
        // §16.b ③: a failed reload after saving (script already undone by the engine) says the change was not applied.
        assertEquals(UiText.Res(R.string.local_proxy_apply_failed), saveErrorText(ZephyrException(ErrorCode.CORE_CRASHED, "zm_reload")))
    }

    @Test fun everyKindHasText() {
        assertEquals(OverrideScriptErrorKind.entries.size, OverrideScriptErrorKind.entries.map(::kindText).toSet().size)
    }

    @Test fun demoEngineHasNoScriptEngine() = runBlocking {
        val e = MockEngine(demo = true)
        assertFalse(e.overrideScriptSupported())
        assertNull(e.overrideScript("sub-1"))
        assertNull(e.overrideScriptStatus("sub-1"))
    }
}
