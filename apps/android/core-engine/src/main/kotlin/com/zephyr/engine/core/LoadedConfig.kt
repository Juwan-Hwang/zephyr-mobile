package com.zephyr.engine.core

import com.zephyr.engine.SubscriptionDiff
import java.security.MessageDigest

/**
 * The runtime config the running core loaded (contract §16.f E33, desktop f157078f). A subscription update — the
 * hourly auto-update most of all — rebuilds the config and hot-reloads only when the result differs from what the
 * core runs: a provider re-serving the same content costs nothing, while a node whose server or password changed
 * (same name, so the node/rule counts of the diff stay 0) or a changed DNS / group block still reaches the core.
 * One per tunnel; only a SHA-256 of the YAML is kept.
 */
class LoadedConfig {
    @Volatile private var digest: String? = null

    /** The core started with or reloaded [config]. */
    fun record(config: String) { digest = digestOf(config) }

    /** Whether [config] is what the core runs now (false before anything was recorded). */
    fun isLoaded(config: String): Boolean = digest == digestOf(config)

    /**
     * Hot-reloads [config] through [zmReload] (`zm_reload`: null on success, else its error). With [onlyIfChanged] an
     * identical config is skipped and [Outcome.Skipped] returned. The config counts as loaded only once [reload]
     * succeeds, so a failed reload is tried again by the next update even when the content did not change.
     */
    suspend fun reload(config: String, onlyIfChanged: Boolean, zmReload: suspend (String) -> String?): Outcome {
        if (onlyIfChanged && isLoaded(config)) return Outcome.Skipped
        val err = zmReload(config)
        if (err == null) record(config)
        return if (err == null) Outcome.Reloaded else Outcome.Failed(err)
    }

    sealed interface Outcome {
        data object Skipped : Outcome
        data object Reloaded : Outcome
        data class Failed(val error: String) : Outcome
    }

    companion object {
        fun digestOf(config: String): String =
            MessageDigest.getInstance("SHA-256").digest(config.toByteArray(Charsets.UTF_8)).joinToString("") { "%02x".format(it) }
    }
}

/**
 * §16.b ③ 连接中: reloads asked for while the tunnel connects, merged into one that runs right after start. The merged
 * reload may skip an unchanged config only when every request it stands for allowed that (subscription updates do,
 * scene / setting changes do not).
 */
class PendingReload {
    private var queued = false
    private var onlyIfChanged = true

    @Synchronized fun add(onlyIfChanged: Boolean) {
        this.onlyIfChanged = if (queued) this.onlyIfChanged && onlyIfChanged else onlyIfChanged
        queued = true
    }

    /**
     * Takes the merged reload: null when nothing is queued and [force] is off; else whether it may skip an unchanged
     * config ([force] = settings changed while connecting → never skipped).
     */
    @Synchronized fun take(force: Boolean): Boolean? {
        if (!queued && !force) return null
        val skippable = !force && onlyIfChanged
        queued = false; onlyIfChanged = true
        return skippable
    }
}

/**
 * Contract §29.c: how a running tunnel reacts to a batch of subscription updates (background auto-update, update all,
 * or one manual update) — at most one reload per batch.
 * - empty batch → null: nothing to do;
 * - some diff `isActive && contentChanged` → false: reload (the config the core reads changed);
 * - otherwise → true: rebuild and reload only when the generated config text differs from the running one
 *   ([LoadedConfig]; catches scenes that use nodes of another subscription and other indirect changes).
 */
object SubscriptionReload {
    fun onlyIfChanged(diffs: List<SubscriptionDiff>): Boolean? = when {
        diffs.isEmpty() -> null
        diffs.any { it.isActive && it.contentChanged } -> false
        else -> true
    }
}
