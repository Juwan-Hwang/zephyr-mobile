package com.zephyr.engine

import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test

/** Contract §26.b: `override_invalid: <kind>: <text>` → [OverrideScriptErrorKind]. */
class OverrideScriptErrorKindTest {
    @Test fun readsKindBehindUniffiPrefix() {
        assertEquals(OverrideScriptErrorKind.SYNTAX, OverrideScriptErrorKind.fromMessage("v1=override_invalid: syntax: Unexpected token"))
        assertEquals(OverrideScriptErrorKind.BAD_RETURN, OverrideScriptErrorKind.fromMessage("override_invalid: bad_return: main missing"))
        assertEquals(OverrideScriptErrorKind.INVALID_OUTPUT, OverrideScriptErrorKind.fromMessage("internal_override: override_invalid:invalid_output: no nodes"))
    }

    @Test fun everyWireNameParses() {
        OverrideScriptErrorKind.entries.forEach { k -> assertEquals(k, OverrideScriptErrorKind.fromMessage("override_invalid: ${k.wire}: x")) }
    }

    @Test fun unknownOrMissingIsNull() {
        assertNull(OverrideScriptErrorKind.fromMessage(null))
        assertNull(OverrideScriptErrorKind.fromMessage("v1=something else"))
        assertNull(OverrideScriptErrorKind.fromMessage("override_invalid: banana: x"))
    }
}
