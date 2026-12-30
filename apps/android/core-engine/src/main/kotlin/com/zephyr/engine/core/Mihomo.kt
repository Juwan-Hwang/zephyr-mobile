package com.zephyr.engine.core

import com.sun.jna.Callback
import com.sun.jna.CallbackThreadInitializer
import com.sun.jna.Library
import com.sun.jna.Native
import com.sun.jna.Pointer
import com.sun.jna.ptr.LongByReference

/**
 * Embedded mihomo (mihomo-mobile, Go c-shared `libzmihomo.so`) over its C ABI. In-process only — Android
 * forbids spawning the core as a child process inside VpnService, and it would double the memory.
 *
 * Every `char*` returned is either null (ok) or an error string owned by Go that must go back through zm_free.
 */
object Mihomo {
    private interface Lib : Library {
        fun zm_start(home: String, config: String, ctlSock: String): Pointer?
        fun zm_reload(config: String): Pointer?
        fun zm_stop()
        fun zm_running(): Int
        fun zm_traffic(up: LongByReference, down: LongByReference, upTotal: LongByReference, downTotal: LongByReference)
        fun zm_memory(): Long
        fun zm_set_memory_limit(bytes: Long)
        fun zm_free_os_memory()
        fun zm_version(): Pointer?
        fun zm_free(p: Pointer?)
        fun zm_logs(since: Long, minLevel: String, limit: Int): Pointer?
        fun zm_url_test(proxiesJson: String, url: String, timeoutMs: Int, concurrency: Int): Pointer?
        fun zm_set_geodata_timeout(ms: Long)
        fun zs_version(): Pointer?
        // Contract §27.c / §30.a (the default build exports stubs answering `kernel_unavailable:`).
        fun zs_start(home: String, config: String, tunFd: Int): Pointer?
        fun zs_reload(config: String): Pointer?
        fun zs_stop()
        fun zs_running(): Int
        fun zs_traffic(up: LongByReference, down: LongByReference, upTotal: LongByReference, downTotal: LongByReference)
        fun zs_set_platform(protect: ProtectFn?, findOwner: FindOwnerFn?, ctx: Pointer?): Pointer?
        fun zs_update_interfaces(json: String): Pointer?
        fun zs_update_default_interface(name: String, index: Int, expensive: Int, constrained: Int): Pointer?
    }

    private val lib: Lib? by lazy { runCatching { Native.load("zmihomo", Lib::class.java) }.getOrNull() }

    val available: Boolean get() = lib != null

    data class Traffic(val upBps: Long, val downBps: Long, val upTotal: Long, val downTotal: Long)

    private fun Lib.take(p: Pointer?): String? = p?.let { val s = it.getString(0, "UTF-8"); zm_free(it); s }

    /** Only when the library itself could not be loaded (dlopen / JNA failed). */
    const val LIB_MISSING = "libzmihomo missing"

    /**
     * Issue #1 (S25 Ultra, e244006): `lib?.run { take(zm_start(…)) } ?: "libzmihomo missing"` — zm_start's null is
     * success, and the elvis turned every successful start into "libzmihomo missing", so the app stopped a core that had
     * started and showed the wrong reason. [LIB_MISSING] now only when [loaded] is false; otherwise the call's own answer.
     */
    inline fun callResult(loaded: Boolean, call: () -> String?): String? = if (loaded) call() else LIB_MISSING

    /** Starts the core; returns null on success or mihomo's error text. */
    fun start(home: String, config: String, ctlSock: String): String? { val l = lib; return callResult(l != null) { l!!.take(l.zm_start(home, config, ctlSock)) } }
    fun reload(config: String): String? { val l = lib; return callResult(l != null) { l!!.take(l.zm_reload(config)) } }
    fun stop() { lib?.zm_stop() }
    val running: Boolean get() = (lib?.zm_running() ?: 0) != 0
    val version: String? get() = lib?.run { take(zm_version()) }
    val memory: Long get() = lib?.zm_memory() ?: 0

    /**
     * Contract §27.c `zs_version()`: "sing-box 1.14.12" when the library is the merged variant, "" for the default
     * build's stub, null without the library or with one older than the symbol (JNA resolves it on first call).
     */
    val singboxVersion: String? get() = lib?.let { l -> runCatching { l.take(l.zs_version()) ?: "" }.getOrNull() }

    /** Soft Go heap cap; keeps the VPN process well under low-memory-killer pressure on 4 GB devices. */
    fun setMemoryLimit(bytes: Long) { lib?.zm_set_memory_limit(bytes) }
    fun trimMemory() { lib?.zm_free_os_memory() }

    /**
     * Contract §20.b: total time `zm_start` / `zm_reload` may spend downloading missing geodata. 0 = local files only
     * (missing → immediate `geodata missing:`), negative = default 15000 ms. False when the library is absent or older
     * than the symbol (JNA resolves it on first call).
     */
    fun setGeodataTimeout(ms: Long): Boolean = lib?.let { runCatching { it.zm_set_geodata_timeout(ms) }.isSuccess } ?: false

    fun traffic(): Traffic? = lib?.let { l ->
        val a = LongByReference(); val b = LongByReference(); val c = LongByReference(); val d = LongByReference()
        // §27.c: one kernel at a time; sing-box answers zs_traffic with the same shape.
        if (singboxRunning) l.zs_traffic(a, b, c, d) else l.zm_traffic(a, b, c, d)
        Traffic(a.value, b.value, c.value, d.value)
    }

    // ── sing-box (contract §27.c, platform callbacks §30) ─────────────────────────────────────────────

    /** `zs_protect_fn`: 0 = protected, anything else fails the connection (fail-closed, §30.e). */
    interface ProtectFn : Callback { fun invoke(ctx: Pointer?, fd: Int): Int }

    /** `zs_find_owner_fn`: malloc'd UTF-8 `{"uid":…,"packages":[…]}` (Go frees it) or NULL. */
    interface FindOwnerFn : Callback {
        fun invoke(ctx: Pointer?, ipProtocol: Int, srcIp: String?, srcPort: Int, dstIp: String?, dstPort: Int): Pointer?
    }

    /** What the VPN process provides to sing-box (§30.e). Called on any Go thread, concurrently; must not block. */
    interface SingboxPlatform {
        /** `VpnService.protect(fd)`; false (or a throw) fails that connection. [fd] belongs to Go: never close or keep it. */
        fun protect(fd: Int): Boolean
        /** Owner JSON (see [SingboxNet.ownerJson]) or null when unknown / unsupported. */
        fun findOwner(ipProtocol: Int, srcIp: String, srcPort: Int, dstIp: String, dstPort: Int): String?
    }

    private class ProtectCb(private val p: SingboxPlatform) : ProtectFn {
        // A throw out of a JNA callback returns 0 (= protected): catch everything and fail closed instead.
        override fun invoke(ctx: Pointer?, fd: Int): Int = try { if (p.protect(fd)) 0 else 1 } catch (_: Throwable) { 1 }
    }

    private class FindOwnerCb(private val p: SingboxPlatform) : FindOwnerFn {
        override fun invoke(ctx: Pointer?, ipProtocol: Int, srcIp: String?, srcPort: Int, dstIp: String?, dstPort: Int): Pointer? = try {
            if (srcIp == null || dstIp == null) null else p.findOwner(ipProtocol, srcIp, srcPort, dstIp, dstPort)?.let(::mallocString)
        } catch (_: Throwable) { null }
    }

    /** C string from `malloc` (JNA's Native.malloc is libc malloc), released by Go with `free`. */
    private fun mallocString(s: String): Pointer? {
        val bytes = s.toByteArray(Charsets.UTF_8)
        val peer = Native.malloc(bytes.size + 1L)
        if (peer == 0L) return null
        return Pointer(peer).apply { write(0, bytes, 0, bytes.size); setByte(bytes.size.toLong(), 0) }
    }

    /**
     * Registered callbacks, strongly held: JNA frees a callback's native stub once its object is collected, and Go may
     * call it until `zs_stop` (§30.a: valid until cleared and stopped).
     */
    @Volatile private var callbacks: Pair<ProtectCb, FindOwnerCb?>? = null

    /**
     * §30.b ①: `zs_set_platform`; null [platform] clears. Go threads that call back stay attached to the JVM and are
     * detached by JNA when they exit (CallbackThreadInitializer detach = false), instead of an attach per socket.
     */
    fun setSingboxPlatform(platform: SingboxPlatform?, withOwner: Boolean = true): String? {
        val l = lib ?: return LIB_MISSING
        if (platform == null) {
            val err = runCatching { l.take(l.zs_set_platform(null, null, null)) }.getOrElse { it.message ?: "zs_set_platform" }
            if (err == null) callbacks = null
            return err
        }
        val protect = ProtectCb(platform)
        val owner = if (withOwner) FindOwnerCb(platform) else null
        val init = CallbackThreadInitializer(true, false, "zs-platform")
        Native.setCallbackThreadInitializer(protect, init)
        owner?.let { Native.setCallbackThreadInitializer(it, init) }
        val prev = callbacks
        callbacks = protect to owner // held before Go can call them
        val err = runCatching { l.take(l.zs_set_platform(protect, owner, null)) }.getOrElse { it.message ?: "zs_set_platform" }
        if (err != null) callbacks = prev
        return err
    }

    /** §30.d: interfaces JSON ([SingboxNet.interfacesJson]); null = accepted. */
    fun singboxInterfaces(json: String): String? { val l = lib ?: return LIB_MISSING; return runCatching { l.take(l.zs_update_interfaces(json)) }.getOrElse { it.message } }

    /** §30.b ②: default network; [index] -1 = none. */
    fun singboxDefaultInterface(name: String, index: Int, expensive: Boolean, constrained: Boolean): String? {
        val l = lib ?: return LIB_MISSING
        return runCatching { l.take(l.zs_update_default_interface(name, index, if (expensive) 1 else 0, if (constrained) 1 else 0)) }.getOrElse { it.message }
    }

    /** §30.b ③: null on success, else the error string (§27.f prefixes, see [SingboxErrors]). */
    fun singboxStart(home: String, config: String, tunFd: Int): String? { val l = lib; return callResult(l != null) { l!!.take(l.zs_start(home, config, tunFd)) } }
    fun singboxReload(config: String): String? { val l = lib; return callResult(l != null) { l!!.take(l.zs_reload(config)) } }
    fun singboxStop() { lib?.let { runCatching { it.zs_stop() } } }
    /** The library exports `zs_*` (every build since contract §27; stubs in the default one). Checked once. */
    private val zsExported: Boolean by lazy { lib?.let { l -> runCatching { l.take(l.zs_version()); true }.getOrDefault(false) } ?: false }
    val singboxRunning: Boolean get() = zsExported && lib?.let { runCatching { it.zs_running() != 0 }.getOrDefault(false) } ?: false

    /** In-process ring buffer (500 lines): `{"seq":n,"lines":[{seq,level,msg,at}]}` newer than [since]. */
    fun logs(since: Long, minLevel: String, limit: Int): String? = lib?.run { take(zm_logs(since, minLevel, limit)) }

    /** Newest sequence number in the ring (0 without the library); lines written after this are newer than it. */
    fun logSeq(): Long = logs(Long.MAX_VALUE, "error", 1)?.let { LogsJson.parse(it).seq } ?: 0L

    /**
     * Issue #1: `zm_start` succeeds even when the TUN listener failed (mihomo only logs it). Waits up to [timeoutMs]
     * for the TUN verdict in the lines after [since]; null = listening or no verdict in time (not treated as failure).
     */
    suspend fun tunStartError(since: Long, timeoutMs: Long = 1_500, pollMs: Long = 50): String? {
        if (lib == null) return null
        val deadline = System.currentTimeMillis() + timeoutMs
        while (true) {
            val lines = logs(since, "info", 200)?.let { LogsJson.parse(it).lines.map { l -> l.message } }.orEmpty()
            when (val o = TunStartCheck.outcome(lines)) {
                is TunStartCheck.Outcome.Failed -> return TunStartCheck.message(o)
                TunStartCheck.Outcome.Listening -> return null
                null -> Unit
            }
            if (System.currentTimeMillis() >= deadline) return null
            kotlinx.coroutines.delay(pollMs)
        }
    }

    /**
     * Temporary outbounds from core `latencyTestBatch` JSON, tested without zm_start (contract §14.w).
     * Returns `{"results":[{name,ms}]}` or `{"error":…}`; blocking, call off the main thread.
     */
    fun urlTest(proxiesJson: String, url: String, timeoutMs: Int, concurrency: Int): String? =
        lib?.run { take(zm_url_test(proxiesJson, url, timeoutMs, concurrency)) }
}
