package com.zephyr.engine.core

import com.zephyr.engine.ErrorCode
import com.zephyr.engine.ZephyrError

/**
 * Contract §27.f / §30.f: `zs_*` error strings by prefix. Android has no `kernel_unavailable` / `kernel_unsupported`
 * codes yet (sing-box is not selectable until core renders its config, §27.e), so an unavailable kernel reports as
 * `core_crashed` with the original text, like any other kernel failure.
 */
object SingboxErrors {
    fun error(raw: String): ZephyrError = ZephyrError(code(raw), raw)

    fun code(raw: String): ErrorCode = when {
        raw.startsWith("kernel_busy:") -> ErrorCode.INTERNAL        // another kernel runs: a platform bug
        raw.startsWith("config_invalid:") -> ErrorCode.INTERNAL     // core rendered JSON sing-box rejects
        raw.startsWith("platform_required:") -> ErrorCode.INTERNAL  // call order bug (§30.f)
        raw.startsWith("not_running:") -> ErrorCode.NOT_RUNNING
        else -> ErrorCode.CORE_CRASHED                               // incl. kernel_unavailable:, as zm_start (§16.b)
    }
}
