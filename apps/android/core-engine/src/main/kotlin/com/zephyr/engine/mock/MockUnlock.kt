package com.zephyr.engine.mock

import com.zephyr.engine.UnlockBasis
import com.zephyr.engine.UnlockCategory
import com.zephyr.engine.UnlockEvidence
import com.zephyr.engine.UnlockResult
import com.zephyr.engine.UnlockSpec
import com.zephyr.engine.UnlockSurface
import com.zephyr.engine.UnlockVerdict

/**
 * Contract §24.a mock: the five records of the desktop's shared sample
 * (`vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json`), returned as is for every node so previews
 * and Paparazzi are stable. `MockUnlockTest` checks them against the sample when the submodule is checked out.
 */
object MockUnlock {
    val results: List<UnlockResult> = listOf(
        UnlockResult(
            id = "openai_api", name = "OpenAI API", category = UnlockCategory.AI, surface = UnlockSurface.API,
            verdict = UnlockVerdict.AVAILABLE, basis = UnlockBasis.SERVICE_RESPONSE, region = "JP",
            evidence = listOf(
                UnlockEvidence("GET api.openai.com/cdn-cgi/trace", "ip=2001:db8:1::1 loc=JP warp=off"),
                UnlockEvidence("GET api.openai.com/v1/models", "401 {\"error\":{\"type\":\"invalid_request_error\"}}"),
            ),
            elapsedMs = 812, verifiedAt = "2026-12-15",
        ),
        UnlockResult(
            id = "claude", name = "Claude", category = UnlockCategory.AI, surface = UnlockSurface.WEB,
            verdict = UnlockVerdict.RESTRICTED, basis = UnlockBasis.SERVICE_RESPONSE, region = "HK", reason = "app-unavailable-in-region",
            evidence = listOf(UnlockEvidence("GET claude.ai/", "302 location=https://claude.ai/app-unavailable-in-region cf-mitigated=-")),
            elapsedMs = 640, verifiedAt = "2026-12-15",
        ),
        UnlockResult(
            id = "netflix", name = "Netflix", category = UnlockCategory.STREAMING, surface = UnlockSurface.STREAM,
            verdict = UnlockVerdict.PARTIAL, basis = UnlockBasis.SERVICE_RESPONSE, region = "US", reason = "originals_only",
            elapsedMs = 2310, verifiedAt = "2026-12-15",
        ),
        UnlockResult(
            id = "codex", name = "Codex CLI", category = UnlockCategory.AI, surface = UnlockSurface.CLI,
            verdict = UnlockVerdict.AVAILABLE, basis = UnlockBasis.INFERRED, region = "JP", noteKey = "codex_inherits_api",
            elapsedMs = 790, verifiedAt = "2026-12-15", ruleStale = true,
        ),
        UnlockResult(
            id = "gemini", name = "Gemini", category = UnlockCategory.AI, surface = UnlockSurface.WEB,
            verdict = UnlockVerdict.UNDETERMINED, basis = UnlockBasis.NONE, reason = "google_sorry",
            evidence = listOf(UnlockEvidence("GET gemini.google.com/app", "302 → google.com/sorry")),
            elapsedMs = 1500, verifiedAt = "2026-12-15",
        ),
    )

    /** Display order of the sample (the real catalogue has more checks). */
    val catalog: List<UnlockSpec> = results.map { UnlockSpec(it.id, it.name, it.category, it.surface) }

    /** How long a mock run takes before the results land. */
    const val RUN_MS = 900L
}
