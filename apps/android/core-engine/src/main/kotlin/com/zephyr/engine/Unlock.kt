package com.zephyr.engine

/**
 * Contract §24.a (v0.12) unlock check: each AI / streaming service's own verdict for one node's exit. Mirrors the
 * core records one to one (camelCase of the desktop `CheckResult` JSON, without the English `note`).
 */
enum class UnlockVerdict {
    AVAILABLE, RESTRICTED,
    /** e.g. Netflix originals only. */
    PARTIAL,
    /** Challenge page, WAF, rate limit, network error or timeout: says nothing about the region. */
    UNDETERMINED,
}

/** Strongest first; [OFFICIAL_LIST] = the edge's country checked against the service's published list. */
enum class UnlockBasis { SERVICE_RESPONSE, OFFICIAL_LIST, INFERRED, NONE }

enum class UnlockCategory { AI, STREAMING }

enum class UnlockSurface { WEB, APP, API, CLI, IDE, STREAM }

data class UnlockSpec(val id: String, val name: String, val category: UnlockCategory, val surface: UnlockSurface)

/** "GET api.openai.com/v1/models" / "401 {…}", already cut by the core. Public addresses and codes, no credentials. */
data class UnlockEvidence(val request: String, val observed: String)

data class UnlockResult(
    val id: String,
    val name: String,
    val category: UnlockCategory,
    val surface: UnlockSurface,
    val verdict: UnlockVerdict,
    val basis: UnlockBasis,
    /** ISO 3166-1 alpha-2, as the service reported it (see [evidence]). */
    val region: String? = null,
    /** The service's own reason (`app-unavailable-in-region`, `originals_only`) or why there is no verdict (`timeout`). */
    val reason: String? = null,
    /** Stable key of an explanatory note (`codex_inherits_api`); the platform translates it, no English text here. */
    val noteKey: String? = null,
    val evidence: List<UnlockEvidence> = emptyList(),
    val elapsedMs: Long = 0,
    /** Date the rule was last confirmed on a real exit, `YYYY-MM-DD`. */
    val verifiedAt: String = "",
    /** The rule has not been confirmed for a while: the service may answer differently now. */
    val ruleStale: Boolean = false,
) {
    /** §24.d: anything weaker than the service's own answer is shown as inferred. */
    val inferred: Boolean get() = basis == UnlockBasis.OFFICIAL_LIST || basis == UnlockBasis.INFERRED
}

object UnlockResults {
    /**
     * §24.b: `recordUnlock` overwrites the node's results as a whole, so a partial run is merged into the previous
     * results first. New results win by id; the order follows [catalog] (ids not in it keep their relative order at
     * the end).
     */
    fun merge(previous: List<UnlockResult>, fresh: List<UnlockResult>, catalog: List<UnlockSpec>): List<UnlockResult> {
        val byId = LinkedHashMap<String, UnlockResult>()
        previous.forEach { byId[it.id] = it }
        fresh.forEach { byId[it.id] = it }
        val order = catalog.withIndex().associate { (i, s) -> s.id to i }
        return byId.values.withIndex()
            .sortedWith(compareBy({ order[it.value.id] ?: Int.MAX_VALUE }, { it.index }))
            .map { it.value }
    }
}
