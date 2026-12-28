package com.zephyr.engine

/**
 * Contract §27.a / §27.b: which kernels this build can run, and which one a connection uses.
 */
object Kernels {
    /**
     * `availableKernels()`: mihomo always; sing-box only when the native library has it linked (`zs_version()` not
     * empty; the default build exports stubs) and core can render its config (§27.e: renderer not vendored yet).
     */
    fun available(singboxLinked: Boolean, singboxRenderer: Boolean): List<KernelKind> =
        if (singboxLinked && singboxRenderer) listOf(KernelKind.MIHOMO, KernelKind.SINGBOX) else listOf(KernelKind.MIHOMO)

    /** The kernel a connection starts: the selected one when this build has it, else mihomo (§27.a). */
    fun effective(selected: KernelKind, available: List<KernelKind>): KernelKind =
        if (selected in available) selected else KernelKind.MIHOMO

    /** The selection is not available here and runs as mihomo; the settings page says so (`kernel.unavailable_fallback`). */
    fun fellBack(selected: KernelKind, available: List<KernelKind>): Boolean = selected !in available

    /** Display names (product names, not translated). */
    fun displayName(k: KernelKind): String = when (k) {
        KernelKind.MIHOMO -> "mihomo"
        KernelKind.SINGBOX -> "sing-box"
    }
}
