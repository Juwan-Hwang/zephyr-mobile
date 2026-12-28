package com.zephyr.engine.core

import com.sun.jna.Library
import com.sun.jna.Native
import com.sun.jna.Pointer
import com.zephyr.engine.ErrorCode
import com.zephyr.engine.UnlockBasis
import com.zephyr.engine.UnlockCategory
import com.zephyr.engine.UnlockEvidence
import com.zephyr.engine.UnlockResult
import com.zephyr.engine.UnlockSpec
import com.zephyr.engine.UnlockSurface
import com.zephyr.engine.UnlockVerdict
import com.zephyr.engine.ZephyrException
import kotlinx.serialization.json.Json
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import java.net.URLEncoder
import com.zephyr.core.mobile.UnlockBasis as CoreBasis
import com.zephyr.core.mobile.UnlockCategory as CoreCategory
import com.zephyr.core.mobile.UnlockEvidence as CoreEvidence
import com.zephyr.core.mobile.UnlockResult as CoreResult
import com.zephyr.core.mobile.UnlockSpec as CoreSpec
import com.zephyr.core.mobile.UnlockSurface as CoreSurface
import com.zephyr.core.mobile.UnlockVerdict as CoreVerdict

/**
 * Contract §24.c/§24.d: the single-node SOCKS5 listener the unlock check runs through. It lives where libzmihomo runs,
 * i.e. the VPN service's process. On Android that service has no `android:process`, so it shares the app process and
 * this seam is a direct call instead of a binder round trip; the outbound still bypasses the tunnel because the app
 * is excluded from its own VPN (`addDisallowedApplication(self)`, TunBridge). Should the service ever move to its own
 * process, an IPC-backed host replaces [MihomoProbe] here and nothing above changes.
 */
interface ProbeListenerHost {
    data class Listener(val id: String, val port: Int, val user: String, val pass: String) {
        /** §24.b: socks5h so the services' names resolve at the node's exit. */
        fun proxyUrl(): String = "socks5h://${enc(user)}:${enc(pass)}@127.0.0.1:$port"
        private fun enc(s: String) = URLEncoder.encode(s, "UTF-8").replace("+", "%20")
        override fun toString() = "Listener(id=$id, port=$port)" // never log the credentials
    }

    /** Whether the listener can be opened at all (library loaded and new enough). */
    val available: Boolean

    /** [proxyJson] = `unlockProbeDefinition`. Throws [ZephyrException] with the listener's error. */
    fun open(proxyJson: String, idleMs: Long): Listener

    /** Idempotent: a listener that already closed on idle is fine. */
    fun close(id: String)
}

/** libzmihomo's `zm_probe_listener_open/close` (§24.c) over JNA, in the process the VPN service runs in. */
object MihomoProbe : ProbeListenerHost {
    private interface Lib : Library {
        fun zm_probe_listener_open(proxyJson: String, idleMs: Long): Pointer?
        fun zm_probe_listener_close(id: String): Int
        fun zm_free(p: Pointer?)
    }

    private val lib: Lib? by lazy { runCatching { Native.load("zmihomo", Lib::class.java) }.getOrNull() }

    /** JNA resolves symbols on first call, so "available" also needs the export (an older .so lacks it). */
    override val available: Boolean by lazy {
        if (lib == null) return@lazy false
        runCatching { com.sun.jna.NativeLibrary.getInstance("zmihomo").getFunction("zm_probe_listener_open") }.isSuccess
    }

    override fun open(proxyJson: String, idleMs: Long): ProbeListenerHost.Listener {
        val l = lib ?: throw ZephyrException(ErrorCode.INTERNAL, Mihomo.LIB_MISSING)
        val p = l.zm_probe_listener_open(proxyJson, idleMs) ?: throw ZephyrException(ErrorCode.INTERNAL, "probe listener: empty answer")
        val text = try { p.getString(0, "UTF-8") } finally { l.zm_free(p) }
        return UnlockMapping.listener(text)
    }

    override fun close(id: String) { runCatching { lib?.zm_probe_listener_close(id) } }
}

/** Core (UniFFI) ↔ engine records, and the listener answer. Pure; covered by `UnlockMappingTest`. */
object UnlockMapping {
    /** Listener idle timeout: the check finishes well within it, and a crashed caller does not leave it open long. */
    const val IDLE_MS = 60_000L
    /** Saved results older than this are not shown (the core keeps them; §24.b `maxAgeMillis`). */
    const val MAX_AGE_MS = 7L * 24 * 60 * 60 * 1000

    private val json = Json { ignoreUnknownKeys = true }

    /** `{"id","port","user","pass"}` or `{"error":"…"}` (§24.c). */
    fun listener(text: String): ProbeListenerHost.Listener {
        val o = runCatching { json.parseToJsonElement(text) as JsonObject }.getOrNull()
            ?: throw ZephyrException(ErrorCode.INTERNAL, "probe listener: bad answer")
        o["error"]?.jsonPrimitive?.contentOrNull?.let { throw ZephyrException(ErrorCode.INTERNAL, "probe listener: $it") }
        val id = o["id"]?.jsonPrimitive?.contentOrNull
        val port = o["port"]?.jsonPrimitive?.intOrNull
        val user = o["user"]?.jsonPrimitive?.contentOrNull
        val pass = o["pass"]?.jsonPrimitive?.contentOrNull
        if (id.isNullOrEmpty() || port == null || port !in 1..65535 || user == null || pass == null) {
            throw ZephyrException(ErrorCode.INTERNAL, "probe listener: incomplete answer")
        }
        return ProbeListenerHost.Listener(id, port, user, pass)
    }

    fun spec(s: CoreSpec) = UnlockSpec(s.id, s.name, category(s.category), surface(s.surface))

    fun result(r: CoreResult) = UnlockResult(
        id = r.id, name = r.name, category = category(r.category), surface = surface(r.surface),
        verdict = verdict(r.verdict), basis = basis(r.basis), region = r.region, reason = r.reason, noteKey = r.noteKey,
        evidence = r.evidence.map { UnlockEvidence(it.request, it.observed) },
        elapsedMs = r.elapsedMs.coerceAtMost(Long.MAX_VALUE.toULong()).toLong(), verifiedAt = r.verifiedAt, ruleStale = r.ruleStale,
    )

    fun toCore(r: UnlockResult) = CoreResult(
        r.id, r.name, coreCategory(r.category), coreSurface(r.surface), coreVerdict(r.verdict), coreBasis(r.basis),
        r.region, r.reason, r.noteKey, r.evidence.map { CoreEvidence(it.request, it.observed) },
        r.elapsedMs.coerceAtLeast(0).toULong(), r.verifiedAt, r.ruleStale,
    )

    private fun category(c: CoreCategory) = when (c) { CoreCategory.AI -> UnlockCategory.AI; CoreCategory.STREAMING -> UnlockCategory.STREAMING }
    private fun coreCategory(c: UnlockCategory) = when (c) { UnlockCategory.AI -> CoreCategory.AI; UnlockCategory.STREAMING -> CoreCategory.STREAMING }

    private fun surface(s: CoreSurface) = when (s) {
        CoreSurface.WEB -> UnlockSurface.WEB; CoreSurface.APP -> UnlockSurface.APP; CoreSurface.API -> UnlockSurface.API
        CoreSurface.CLI -> UnlockSurface.CLI; CoreSurface.IDE -> UnlockSurface.IDE; CoreSurface.STREAM -> UnlockSurface.STREAM
    }
    private fun coreSurface(s: UnlockSurface) = when (s) {
        UnlockSurface.WEB -> CoreSurface.WEB; UnlockSurface.APP -> CoreSurface.APP; UnlockSurface.API -> CoreSurface.API
        UnlockSurface.CLI -> CoreSurface.CLI; UnlockSurface.IDE -> CoreSurface.IDE; UnlockSurface.STREAM -> CoreSurface.STREAM
    }

    private fun verdict(v: CoreVerdict) = when (v) {
        CoreVerdict.AVAILABLE -> UnlockVerdict.AVAILABLE; CoreVerdict.RESTRICTED -> UnlockVerdict.RESTRICTED
        CoreVerdict.PARTIAL -> UnlockVerdict.PARTIAL; CoreVerdict.UNDETERMINED -> UnlockVerdict.UNDETERMINED
    }
    private fun coreVerdict(v: UnlockVerdict) = when (v) {
        UnlockVerdict.AVAILABLE -> CoreVerdict.AVAILABLE; UnlockVerdict.RESTRICTED -> CoreVerdict.RESTRICTED
        UnlockVerdict.PARTIAL -> CoreVerdict.PARTIAL; UnlockVerdict.UNDETERMINED -> CoreVerdict.UNDETERMINED
    }

    private fun basis(b: CoreBasis) = when (b) {
        CoreBasis.SERVICE_RESPONSE -> UnlockBasis.SERVICE_RESPONSE; CoreBasis.OFFICIAL_LIST -> UnlockBasis.OFFICIAL_LIST
        CoreBasis.INFERRED -> UnlockBasis.INFERRED; CoreBasis.NONE -> UnlockBasis.NONE
    }
    private fun coreBasis(b: UnlockBasis) = when (b) {
        UnlockBasis.SERVICE_RESPONSE -> CoreBasis.SERVICE_RESPONSE; UnlockBasis.OFFICIAL_LIST -> CoreBasis.OFFICIAL_LIST
        UnlockBasis.INFERRED -> CoreBasis.INFERRED; UnlockBasis.NONE -> CoreBasis.NONE
    }
}
