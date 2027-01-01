package com.zephyr.engine.core

/**
 * Hot reload of a running sing-box (contract §27.d / §27.j step 5), kept out of the VPN bridge so it is unit tested.
 *
 * Every render carries a fresh controller secret, and `zs_reload` runs the new one. So:
 * - an unchanged config (apart from that secret) is skipped when [onlyIfChanged] allows it, and the old secret stays;
 * - [publish] is called with the new render only once `zs_reload` succeeded (the live controller then dials with the
 *   new Bearer); on failure nothing is published.
 * Returns null when applied or skipped, else the `zs_reload` error.
 */
object SingboxReload {
    suspend fun apply(
        loaded: LoadedConfig,
        next: CoreEngine.SingboxConfig,
        onlyIfChanged: Boolean,
        zsReload: suspend (String) -> String?,
        publish: (CoreEngine.SingboxConfig) -> Unit,
    ): String? = when (val o = loaded.reload(next.json, onlyIfChanged, next.controller.secret, zsReload)) {
        LoadedConfig.Outcome.Skipped -> null
        LoadedConfig.Outcome.Reloaded -> { publish(next); null }
        is LoadedConfig.Outcome.Failed -> o.error
    }
}
