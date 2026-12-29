package com.zephyr.engine.core

import com.zephyr.engine.ErrorCode
import com.zephyr.engine.ZephyrError

/**
 * Contract §27.f / §30.f: kernel error strings by prefix (`zs_*`, and `zm_start` / `zm_reload`'s `kernel_busy:`), plus
 * core's `kernel_unavailable` / `kernel_unsupported` from rendering (§27.e). The full text stays in the message (logs,
 * 错误详情); the UI localises by code.
 */
object SingboxErrors {
    const val KERNEL_UNAVAILABLE = "kernel_unavailable"
    const val KERNEL_UNSUPPORTED = "kernel_unsupported"

    fun error(raw: String): ZephyrError = ZephyrError(code(raw), raw)

    fun code(raw: String): ErrorCode {
        val t = raw.trimStart()
        return when {
            t.startsWith("$KERNEL_UNAVAILABLE:") -> ErrorCode.KERNEL_UNAVAILABLE
            t.startsWith("$KERNEL_UNSUPPORTED:") -> ErrorCode.KERNEL_UNSUPPORTED
            t.startsWith("kernel_busy:") -> ErrorCode.INTERNAL        // another kernel runs: a platform bug
            t.startsWith("config_invalid:") -> ErrorCode.INTERNAL     // core rendered JSON sing-box rejects
            t.startsWith("platform_required:") -> ErrorCode.INTERNAL  // call order bug (§30.f)
            t.startsWith("not_running:") -> ErrorCode.NOT_RUNNING
            else -> ErrorCode.CORE_CRASHED                             // as zm_start (§16.b)
        }
    }

    /**
     * Core's `runtimeConfig` / `runtimeConfigFor` report the two kernel codes inside a `MobileError` message (no new
     * variant, §26.e precedent): `kernel_unavailable` / `kernel_unsupported` anywhere in it wins over the default
     * mapping. Null = not a kernel error.
     */
    fun fromCoreMessage(message: String): ErrorCode? = when {
        message.contains(KERNEL_UNSUPPORTED) -> ErrorCode.KERNEL_UNSUPPORTED
        message.contains(KERNEL_UNAVAILABLE) -> ErrorCode.KERNEL_UNAVAILABLE
        else -> null
    }
}
