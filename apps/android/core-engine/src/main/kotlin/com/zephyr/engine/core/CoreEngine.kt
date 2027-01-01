package com.zephyr.engine.core

import com.zephyr.core.mobile.MobileCore
import com.zephyr.core.mobile.MobileException
import com.zephyr.core.mobile.DnsConfig
import com.zephyr.core.mobile.FetchedSubscription
import com.zephyr.core.mobile.RuntimeOptions
import com.zephyr.core.mobile.TunConfig
import com.zephyr.core.mobile.TunStackKind
import kotlinx.coroutines.flow.emitAll
import kotlinx.coroutines.flow.map
import com.zephyr.core.mobile.SceneKind as CoreSceneKind
import com.zephyr.core.mobile.SceneSource as CoreSceneSource
import com.zephyr.core.mobile.TraceTarget as CoreTraceTarget
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.filter
import com.zephyr.core.mobile.ProxyMode as CoreMode
import com.zephyr.engine.ErrorCode
import com.zephyr.engine.ImportSource
import com.zephyr.engine.OverrideScriptErrorKind
import com.zephyr.engine.OverrideScriptLog
import com.zephyr.engine.OverrideScriptRun
import com.zephyr.engine.Subscription
import com.zephyr.engine.SubscriptionsSummary
import com.zephyr.engine.LayerKind
import com.zephyr.engine.NodeIndex
import com.zephyr.engine.NodePage
import com.zephyr.engine.NodeQueryResult
import com.zephyr.engine.NodeSummary
import com.zephyr.engine.RegionSection
import com.zephyr.engine.RuleLayer
import com.zephyr.engine.RuleStats
import com.zephyr.engine.RuleTrace
import com.zephyr.engine.ZephyrEngine
import com.zephyr.engine.UsageSummary
import com.zephyr.engine.StorageInfo
import com.zephyr.engine.CommandSuggestion
import com.zephyr.engine.ZephyrError
import com.zephyr.engine.ZephyrException
import com.zephyr.engine.mock.MockCatalog
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flatMapLatest
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.flowOn
import kotlinx.coroutines.flow.merge
import kotlinx.coroutines.flow.onStart
import com.zephyr.engine.*
import kotlinx.coroutines.withContext
import kotlinx.coroutines.launch
import kotlinx.coroutines.async
import com.zephyr.core.mobile.LayerKind as CoreLayerKind
import com.zephyr.core.mobile.NodeRow as CoreRow
import com.zephyr.core.mobile.RegionSection as CoreSection

/**
 * Engine backed by the Rust core (core-mobile via UniFFI). Node index/search/rows and rule tests go to
 * [MobileCore] once it has data; everything else (and every call when the native library is absent,
 * e.g. JVM screenshot tests or builds without `-Pzephyr.rust=true`) stays on [fallback].
 *
 * Threading: UniFFI calls are blocking FFI; they run on [io] so the main thread never touches JNA.
 */
@OptIn(ExperimentalCoroutinesApi::class)
class CoreEngine(
    private val fallback: ZephyrEngine,
    private val dataDir: String? = null,
    private val io: CoroutineDispatcher = Dispatchers.IO,
    /**
     * Whether [fallback]'s synthetic catalogue may stand in for an empty native store. True for debug,
     * screenshots and tests; false in release, where an empty store means "no subscription yet" and the
     * UI shows its empty state instead of fake nodes. Overridden by [mockDataFor] when that is set.
     */
    mockData: Boolean = true,
    /**
     * Issue #1 (S25 Ultra): decides [mockData] once the native libraries have (or have not) loaded, so a debug build
     * on a real device with the cores packaged never shows the mock catalogue. Argument: both native libraries loaded.
     * Null = use [mockData] as given (tests, screenshots).
     */
    mockDataFor: ((nativeLoaded: Boolean) -> Boolean)? = null,
    /** mihomo's REST controller while the embedded core runs, else null (VPN off, tests, screenshots). */
    private val live: () -> LivePort? = { null },
    private val tick: Long = 1_000,
    private val clock: () -> Long = System::currentTimeMillis,
    /** Test seam; null = the §16.i fetcher ([SubscriptionFetcher]) with the core's SSRF policy and the tunnel route. */
    fetcher: ((String) -> SubscriptionFetcher.Fetched)? = null,
    geoDownloader: ((String, java.io.File) -> Unit)? = null,
    /** App version for the fetch User-Agent (§16.i ②). */
    private val appVersion: String = "dev",
    private val tcpPing: suspend (String, Int) -> Int = TcpPinger.probe,
    /** §24.c listener for the unlock check (the VPN service's process; see [ProbeListenerHost]). */
    private val probeHost: ProbeListenerHost = MihomoProbe,
) : ZephyrEngine by fallback {

    private val core: MobileCore? = dataDir?.let { dir ->
        try { MobileCore(dir) } catch (_: Throwable) { null } // UnsatisfiedLinkError / missing .so → mock
    }

    /** See the constructor's `mockData` / `mockDataFor`; resolved after [core] tried to load. */
    private val mockData: Boolean = mockDataFor?.invoke(core != null && runCatching { Mihomo.available }.getOrDefault(false)) ?: mockData

    /** Whether the mock catalogue stands in for missing native data (debug without native libs, demo). */
    val usesMockData: Boolean get() = mockData

    private val bg = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.SupervisorJob() + io)

    // ── §16.i subscription / rule-set / GEO fetching ─────────────────────────────────────────────────
    /** Set by the platform from its network monitor; false → `network_unavailable` before any request. */
    @Volatile var online: () -> Boolean = { true }

    private val fetchPolicy by lazy { SubscriptionFetcher.corePolicy(core != null) }

    private fun fetchOptions(): SubscriptionFetcher.Options {
        val ua = SubscriptionFetcher.userAgent(appVersion, runCatching { android.os.Build.VERSION.RELEASE }.getOrNull(), runCatching { Mihomo.version }.getOrNull())
        // §16.i ④: the app is outside its own VPN, so while the tunnel runs it fetches through the loopback mixed port.
        // Either kernel: sing-box renders the same `localProxy` as its mixed inbound (§27.b), same port and credential.
        val route = activeProxyPort.takeIf { it > 0 && kernelRunning() }?.let { SubscriptionFetcher.Route(it, activeProxyAuth) }
        return SubscriptionFetcher.Options(fetchPolicy, ua, route, runCatching { online() }.getOrDefault(true))
    }

    private val fetcher: (String) -> SubscriptionFetcher.Fetched = fetcher ?: { url -> SubscriptionFetcher.fetch(url, fetchOptions()) }
    private val geoDownloader: (String, java.io.File) -> Unit = geoDownloader ?: { u, f -> SubscriptionFetcher.download(u, f, fetchOptions()) }

    /** Keeps `network_unavailable` / `subscription_invalid` / `subscription_fetch_failed` from the fetcher (§16.i ⑤). */
    private fun fetchOrThrow(url: String): SubscriptionFetcher.Fetched = try { fetcher(url) } catch (e: ZephyrException) { throw e } catch (t: Throwable) {
        throw ZephyrException(ErrorCode.SUBSCRIPTION_FETCH_FAILED, t.message ?: "fetch failed")
    }

    /**
     * Rule sets referenced by the active subscription (RULE-SET, contract §14.w): fetch each due one and
     * compile it into its rules-page layer. mrs (binary) is not supported by the core yet. Returns how many compiled.
     */
    suspend fun refreshRuleProviders(force: Boolean = false): Int {
        val c = core ?: return 0
        val list = withContext(io) { runCatching { c.ruleProviders(clock()) }.getOrDefault(emptyList()) }
        var done = 0
        for (p in list) {
            if (!(force || p.due) || p.format.equals("mrs", ignoreCase = true)) continue
            val ok = withContext(io) { runCatching { val got = fetcher(p.url); c.compileRuleProvider(p.name, got.body, clock()) }.isSuccess }
            if (ok) done++
        }
        // GEOSITE / GEOIP layers (§14.v): download due .dat files (old file kept on failure), then compile.
        val geo = withContext(io) { runCatching { c.geoSources(clock()) }.getOrDefault(emptyList()) }
        for (g in geo) {
            if (!(force || g.due) || g.codes.isEmpty()) continue
            val n = withContext(io) {
                runCatching { geoDownloader(g.url, java.io.File(g.path)) }
                runCatching { c.compileGeo(g.kind, clock()).toInt() }.getOrDefault(0)
            }
            done += n
        }
        if (done > 0) invalidateRules()
        return done
    }

    private fun refreshRuleProvidersLater() { bg.launch { runCatching { refreshRuleProviders() } } }

    /** True when the native core is loaded (not necessarily populated). */
    val isNative: Boolean get() = core != null

    @Volatile private var nodesReady: Boolean? = null
    @Volatile private var rulesReady: Boolean? = null

    /**
     * Issue #1 (S25 Ultra): bumped whenever the node library may have changed (subscription import / update / delete,
     * mock seeding), so flows that decided "no nodes yet" at collection time ([scenes]) re-check instead of staying
     * on the empty / mock branch until the app restarts.
     */
    private val libraryVersion = kotlinx.coroutines.flow.MutableStateFlow(0)

    /** Node library changed: forget the cached readiness of nodes and rules and wake [libraryVersion] collectors. */
    private fun invalidateLibrary() {
        nodesReady = null
        rulesReady = null
        libraryVersion.value++
    }

    /** Rule layers changed (rule sets / GEO compiled): the next [rules] call reads the store again. */
    private fun invalidateRules() { rulesReady = null }

    @Volatile private var corruptRebuilt = false

    /**
     * §16.b ① `Corrupt` at startup (nodeIndex / ruleStats): rebuild the stores from the saved subscriptions once,
     * then read again; a second `Corrupt` is reported as `internal`. Blocking; call on [io].
     */
    private fun <T> rebuildOnCorrupt(c: MobileCore, read: () -> T): T = try { read() } catch (e: MobileException.Corrupt) {
        if (corruptRebuilt) throw e
        corruptRebuilt = true
        android.util.Log.w("Zephyr", "store corrupt (${e.message}): rebuilding from subscriptions once")
        c.rebuildFromSubscriptions(null)
        read()
    }

    private suspend fun nodes(): MobileCore? {
        val c = core ?: return null
        nodesReady?.let { return if (it) c else null }
        val ok = withContext(io) { runCatching { rebuildOnCorrupt(c) { c.nodeIndex() }.total > 0uL }.getOrDefault(false) }
        nodesReady = ok
        return if (ok) c else null
    }

    private suspend fun rules(): MobileCore? {
        val c = core ?: return null
        if (rulesReady == true) return c
        val ok = withContext(io) { runCatching { rebuildOnCorrupt(c) { c.ruleStats() }.total > 0uL }.getOrDefault(false) }
        // Issue #1: only a positive answer is cached. Rule layers compile after import (subscription rules, then rule
        // sets / GEO in the background); a cached "not yet" kept 规则 on the mock / empty stats until a restart.
        rulesReady = ok.takeIf { it }
        return if (ok) c else null
    }

    /** Builds the deterministic mock catalogue inside the native store (dev/demo only). */
    suspend fun seedMockNodes(scale: Double) {
        val c = core ?: return
        withContext(io) { wrap { c.rebuildMockNodes(scale) } }
        invalidateLibrary()
    }

    // ── Subscriptions (core-mobile owns parsing/storage; the platform only fetches) ──────────────────
    private val subsState = kotlinx.coroutines.flow.MutableStateFlow<List<Subscription>?>(null)
    private val realSubs: Boolean get() = core != null || !mockData

    private suspend fun refreshSubs(): List<Subscription> {
        val c = core ?: return emptyList<Subscription>().also { subsState.value = it }
        return withContext(io) { wrap { c.subscriptions() }.map(::sub) }.also { subsState.value = it }
    }

    /**
     * Issue #1 (S25 Ultra): Home's 订阅 card was empty while `connect` found `active=sub-1-…`. The list was read from the
     * store once per process (only while the cache was null) and a failed read ended the flow; now every new collector
     * (Home coming back, the sheet opening) re-reads the store, and a failed read keeps the last list instead of
     * ending the stream. Independent of the tunnel: the store is the source, not the running core.
     */
    override fun subscriptions(): Flow<List<Subscription>> =
        if (!realSubs) fallback.subscriptions()
        else flow {
            try { refreshSubs() } catch (e: kotlinx.coroutines.CancellationException) { throw e } catch (t: Throwable) {
                runCatching { android.util.Log.w("Zephyr", "subscriptions: ${t.message}") }
                if (subsState.value == null) subsState.value = emptyList()
            }
            emitAll(subsState.filterNotNull())
        }

    override suspend fun subscriptionsSummary(): SubscriptionsSummary {
        val c = core ?: return if (mockData) fallback.subscriptionsSummary() else SubscriptionsSummary(0, 0)
        return withContext(io) { wrap { c.subscriptionsSummary() } }.let { SubscriptionsSummary(it.count.toInt(), it.totalNodes.toLong()) }
    }

    /** §15: the core parses (single source of truth); Kotlin twin when the native library is absent (tests, mock). */
    override fun parseImportPayload(payload: String): com.zephyr.engine.ImportPayload {
        if (core == null) return com.zephyr.engine.ImportPayloads.parse(payload)
        val p = try { com.zephyr.core.mobile.parseImportPayload(payload) } catch (e: MobileException) {
            val cat = if (e is MobileException.SubscriptionInvalid) com.zephyr.engine.ImportPayloadException.Category.SUBSCRIPTION_INVALID
            else com.zephyr.engine.ImportPayloadException.Category.INVALID
            // Core says "导入码版本 vN 过新"; the Kotlin twin knows the shape, so ask it which case this is.
            val tooNew = runCatching { com.zephyr.engine.ImportPayloads.parse(payload); false }
                .getOrElse { (it as? com.zephyr.engine.ImportPayloadException)?.versionTooNew == true }
            throw com.zephyr.engine.ImportPayloadException(cat, e.message ?: e.javaClass.simpleName, versionTooNew = tooNew)
        }
        val kind = when (p.kind) {
            com.zephyr.core.mobile.ImportPayloadKind.ZEPHYR -> com.zephyr.engine.ImportPayloadKind.ZEPHYR
            com.zephyr.core.mobile.ImportPayloadKind.CLASH_INSTALL -> com.zephyr.engine.ImportPayloadKind.CLASH_INSTALL
            com.zephyr.core.mobile.ImportPayloadKind.URL -> com.zephyr.engine.ImportPayloadKind.URL
        }
        return com.zephyr.engine.ImportPayload(kind, p.items.map { com.zephyr.engine.ImportItem(it.name, it.url, it.autoUpdateHours) })
    }

    /**
     * url / qr / clipboard go through §15 (desktop sync codes, clash:// install links, bare links; possibly several);
     * a whole Clash config pasted from the clipboard and file imports are local profiles. Returns the first import.
     */
    override suspend fun importSubscription(source: ImportSource, payload: String): Subscription {
        val c = core ?: return if (mockData) fallback.importSubscription(source, payload) else throw noCore()
        val p = payload.trim()
        if (p.isEmpty()) throw ZephyrException(ErrorCode.SUBSCRIPTION_INVALID, "empty")
        val local = source == ImportSource.FILE || (source == ImportSource.CLIPBOARD && com.zephyr.engine.ImportPayloads.looksLikeConfig(p))
        if (local) return withContext(io) { importOne(c, null, p, null, null).also { afterImport() } }
        val items = try { parseImportPayload(p).items } catch (e: com.zephyr.engine.ImportPayloadException) {
            throw ZephyrException(ErrorCode.SUBSCRIPTION_INVALID, e.message ?: "invalid")
        }
        return withContext(io) {
            var first: Subscription? = null
            try { for (it in items) { val s = importOne(c, it.url, p, it.name, it.autoUpdateHours); if (first == null) first = s } }
            finally { if (first != null) afterImport() }
            first ?: throw ZephyrException(ErrorCode.CANCELLED, "nothing imported")
        }
    }

    override suspend fun importItem(source: ImportSource, item: com.zephyr.engine.ImportItem): Subscription {
        val c = core ?: return if (mockData) fallback.importItem(source, item) else throw noCore()
        return withContext(io) { importOne(c, item.url.trim(), item.url, item.name, item.autoUpdateHours).also { afterImport() } }
    }

    /** Fetches (when [url] is set) and imports one. Name: payload's > the response's file name > host. */
    private suspend fun importOne(c: MobileCore, url: String?, body: String, name: String?, autoHours: Int?): Subscription {
        if (url != null && !(url.startsWith("https://", true) || url.startsWith("http://", true))) throw ZephyrException(ErrorCode.SUBSCRIPTION_INVALID, "not a subscription link")
        val got = if (url != null) {
            fetchOrThrow(url)
        } else SubscriptionFetcher.Fetched(body, null, null)
        val n = name ?: got.fileName?.takeIf { it.isNotBlank() } ?: defaultName(url ?: body, url != null)
        val hours = autoHours ?: runCatching { fallback.settings().first().autoUpdateHours }.getOrDefault(12)
        val s = wrapImport { c.importSubscription(n, url, FetchedSubscription(got.body, got.userInfo, clock()), hours, null) }
        scriptSamples?.write(s.id, got.body) // §26.b test-run sample
        invalidateLibrary()
        return sub(s)
    }

    /** Core's Invalid on import is about the subscription, not a rule (audit E43 / iOS parity). */
    private inline fun <T> wrapImport(block: () -> T): T = wrap(ErrorMapping.Call.IMPORT_SUBSCRIPTION, block)

    private suspend fun afterImport() {
        refreshSubs()
        invalidateLibrary()
        refreshRuleProvidersLater()
    }

    /**
     * Contract §29.c (§16.f E33): while the tunnel runs, a successful update reloads once, gated by
     * [SubscriptionReload]: the active subscription's body changed (`isActive && contentChanged`) → reload; otherwise
     * only when the rebuilt config differs from the one the core runs ([LoadedConfig], desktop f157078f) — scenes may
     * use nodes from another subscription. A failed reload is `core_crashed`.
     */
    override suspend fun updateSubscription(id: String): SubscriptionDiff {
        val c = core ?: return if (mockData) fallback.updateSubscription(id) else throw noCore()
        val d = fetchAndUpdate(c, id)
        reloadAfterUpdates(listOf(d))
        return d
    }

    /** §29.c: one reload at most for a batch of updates; nothing when the batch is empty. */
    private suspend fun reloadAfterUpdates(diffs: List<SubscriptionDiff>) {
        val onlyIfChanged = SubscriptionReload.onlyIfChanged(diffs) ?: return
        reloadIfRunning(onlyIfChanged)
    }

    /** Fetch + core update, no reload (callers merge reloads). */
    private suspend fun fetchAndUpdate(c: MobileCore, id: String): SubscriptionDiff = withContext(io) {
        val url = wrap { c.subscriptionFetchUrl(id) } ?: throw ZephyrException(ErrorCode.SUBSCRIPTION_INVALID, "local profile")
        val got = fetchOrThrow(url)
        val d = wrap(ErrorMapping.Call.UPDATE_SUBSCRIPTION) { c.updateSubscription(id, FetchedSubscription(got.body, got.userInfo, clock()), null) }
        scriptSamples?.write(id, got.body) // §26.b test-run sample
        invalidateLibrary(); refreshSubs(); refreshRuleProvidersLater(); diff(d)
    }

    override suspend fun previewUpdate(id: String): SubscriptionDiff {
        val c = core ?: return if (mockData) fallback.previewUpdate(id) else throw noCore()
        return withContext(io) {
            val url = wrap { c.subscriptionFetchUrl(id) } ?: throw ZephyrException(ErrorCode.SUBSCRIPTION_INVALID, "local profile")
            val got = fetchOrThrow(url)
            diff(wrap(ErrorMapping.Call.PREVIEW_SUBSCRIPTION_UPDATE) { c.previewSubscriptionUpdate(id, FetchedSubscription(got.body, got.userInfo, clock())) })
        }
    }

    override suspend fun updateAll(): List<SubscriptionDiff> {
        val c = core ?: return if (mockData) fallback.updateAll() else emptyList()
        val ids = withContext(io) { wrap { c.subscriptions() }.filter { it.url != null }.map { it.id } }
        val out = ids.mapNotNull { runCatching { fetchAndUpdate(c, it) }.getOrNull() }
        reloadAfterUpdates(out) // §29.c: merged into one reload
        return out
    }

    /**
     * Background refresh: updates every subscription whose auto-update interval has elapsed. While the core runs it
     * reloads at most once, per contract §29.c ([SubscriptionReload]); usage / expiry-only updates → no reload.
     * Returns the ids that updated; failures are left for the next run (core keeps them due).
     */
    suspend fun updateDue(): List<String> {
        val c = core ?: return emptyList()
        val due = withContext(io) { wrap { c.dueSubscriptions(clock()) } }
        val results = due.mapNotNull { id -> runCatching { fetchAndUpdate(c, id) }.getOrNull()?.let { id to it } }
        runCatching { refreshRuleProviders() } // hourly worker: also picks up rule sets whose own interval elapsed
        // §29.c: any updated subscription (not only the active one) → at most one reload.
        runCatching { reloadAfterUpdates(results.map { it.second }) }
            .onFailure { android.util.Log.w("Zephyr", "auto-update reload failed: ${it.message}") }
        return results.map { it.first }
    }

    override suspend fun deleteSubscription(id: String) {
        val c = core ?: return if (mockData) fallback.deleteSubscription(id) else throw noCore()
        withContext(io) { wrap { c.deleteSubscription(id) } }
        scriptSamples?.delete(id)
        invalidateLibrary()
        refreshSubs()
    }

    /**
     * Contract §22.a: core moves [id] to the front, saves and re-syncs rule layer 2 (node library untouched). Only when
     * the order changed: subscribers get the new list and a running tunnel rebuilds its config from the new first
     * subscription and reloads (§16.b ③: not running → the next start reads it; connecting → queued; a failed reload
     * is `core_crashed`, the new order stays saved).
     */
    // ── Contract §26: override script ───────────────────────────────────────────────────────────────
    /** §26.b / §26.f: false without the native core or when it was built without the `script` feature. */
    override fun overrideScriptSupported(): Boolean =
        core != null && runCatching { com.zephyr.core.mobile.overrideScriptSupported() }.getOrDefault(false)

    override suspend fun overrideScript(subscriptionId: String): String? {
        val c = core ?: return fallback.overrideScript(subscriptionId)
        return withContext(io) { wrap { c.overrideScript(subscriptionId) } }
    }

    override suspend fun overrideScriptStatus(subscriptionId: String): OverrideScriptRun? {
        val c = core ?: return fallback.overrideScriptStatus(subscriptionId)
        return withContext(io) { wrap { c.overrideScriptStatus(subscriptionId) } }?.let(::scriptRun)
    }

    /**
     * §26.b: core runs the script on the raw body and saves it (a failing script changes nothing → `override_invalid`).
     * Then §16.b ③ like a subscription update: not running → nothing; connecting → queued; connected → rebuild + reload
     * when the config changed. A failed reload calls `undoOverrideScript` (old script, effective body and status back,
     * not re-run) and rethrows (`core_crashed` for `zm_reload`).
     */
    override suspend fun setOverrideScript(subscriptionId: String, source: String?): OverrideScriptRun? {
        val c = core ?: return fallback.setOverrideScript(subscriptionId, source)
        val src = source?.takeIf { it.isNotBlank() }
        val run = withContext(io) { wrap(ErrorMapping.Call.SET_OVERRIDE_SCRIPT) { c.setOverrideScript(subscriptionId, src) } }
        afterScriptChange()
        try {
            reloadIfRunning(onlyIfChanged = true)
        } catch (t: Throwable) {
            withContext(io) { runCatching { c.undoOverrideScript(subscriptionId) }.onFailure { android.util.Log.w("Zephyr", "undoOverrideScript failed: ${it.message}") } }
            afterScriptChange()
            throw t
        }
        run?.message?.let { m -> android.util.Log.i("Zephyr", "override script: ${redactDiagnostic(m)}") }
        return run?.let(::scriptRun)
    }

    /** §26.b test-run samples (raw bodies), next to core's data. */
    private val scriptSamples: ScriptSamples? = dataDir?.let { ScriptSamples(java.io.File(it, "script-samples")) }

    /**
     * §26.b `testOverrideScript`: runs [source] on the subscription's raw body without saving. Sample: the body cached at
     * import / update ([ScriptSamples]); when there is none, the subscription is fetched once (a local profile imported
     * before the cache existed has no source → `subscription_invalid`). A failing script is in the result, not thrown.
     */
    override suspend fun testOverrideScript(subscriptionId: String, source: String): OverrideScriptRun {
        val c = core ?: return fallback.testOverrideScript(subscriptionId, source)
        return withContext(io) {
            val sample = scriptSamples?.read(subscriptionId) ?: run {
                val url = wrap { c.subscriptionFetchUrl(subscriptionId) } ?: throw ZephyrException(ErrorCode.SUBSCRIPTION_INVALID, "local profile: no sample")
                fetchOrThrow(url).body.also { scriptSamples?.write(subscriptionId, it) }
            }
            scriptRun(wrap(ErrorMapping.Call.TEST_OVERRIDE_SCRIPT) { c.testOverrideScript(source, sample) })
        }
    }

    /** The node library and subscription rules (layer 2) were rebuilt from the new effective body. */
    private suspend fun afterScriptChange() {
        invalidateLibrary()
        invalidateRules()
        runCatching { refreshSubs() }
        scenesBump.value++
    }

    private fun scriptRun(r: com.zephyr.core.mobile.OverrideScriptRun) = OverrideScriptRun(
        ok = r.ok,
        error = r.error?.let { e -> OverrideScriptErrorKind.entries.firstOrNull { it.name == e.name } },
        message = r.message,
        logs = r.logs.map { OverrideScriptLog(it.level, it.message) },
        ignoredKeys = r.ignoredKeys,
        durationMs = r.durationMs.toLong(),
        nodeCount = r.nodeCount,
        diff = r.diff?.let(::diff),
    )

    override suspend fun setActiveSubscription(id: String): List<Subscription> {
        val c = core ?: return if (mockData) fallback.setActiveSubscription(id) else throw noCore()
        val (before, list) = withContext(io) {
            val b = runCatching { c.subscriptions().firstOrNull()?.id }.getOrNull()
            b to wrap { c.setActiveSubscription(id) }.map(::sub)
        }
        if (before == id) return list
        subsState.value = list
        invalidateLibrary() // rule layer 2 and the scenes' source changed with the active subscription
        reloadIfRunning()
        return list
    }

    /** Contract §27.i: whether core can render sing-box config (`singboxRendererAvailable()`); false without the core. */
    val singboxRendererAvailable: Boolean
        get() = core != null && runCatching { com.zephyr.core.mobile.singboxRendererAvailable() }.getOrDefault(false)

    /**
     * Contract §27.e ①: nodes core dropped from the sing-box config (`RuntimeConfig.dropped`), by name. Set by the
     * sing-box bridge once a rendered config started or reloaded (never from a preflight or failed render), cleared when
     * mihomo runs.
     */
    @Volatile var droppedNodes: Set<String> = emptySet()

    override fun kernelUnsupportedNodes(): Set<String> = droppedNodes

    /** Contract §27.b: intersect what the library links (`zs_version`) with what core can render. */
    override fun availableKernels(): List<com.zephyr.engine.KernelKind> = com.zephyr.engine.Kernels.available(
        singboxLinked = isNative && !Mihomo.singboxVersion.isNullOrEmpty(),
        singboxRenderer = singboxRendererAvailable,
    )

    /** Contract §22.b: core `redactDiagnostic`; the Kotlin fallback only when the native library is not loaded. */
    override fun redactDiagnostic(text: String): String {
        if (core == null) return com.zephyr.engine.Diagnostics.fallbackRedact(text)
        return try { com.zephyr.core.mobile.redactDiagnostic(text) } catch (_: Throwable) { com.zephyr.engine.Diagnostics.fallbackRedact(text) }
    }

    // ── Runtime config for the embedded mihomo (TunBridge.Embedded) ─────────────────────────────────
    /**
     * Contract §14.w: the active subscription is the first in the list, the same one core compiles into rule layer 2
     * (audit E17). No separate pointer is kept; a stale `active-subscription` file from older builds is removed.
     */
    suspend fun activeSubscription(): String? {
        val c = core ?: return null
        return withContext(io) { runCatching { c.subscriptions().firstOrNull()?.id }.getOrNull() }
    }

    init { dataDir?.let { runCatching { java.io.File(it, "active-subscription").delete() } } }

    private suspend fun runtimeOptions(tunFd: Int?, controllerSocket: String, settings: Settings, mode: ProxyMode, kernel: com.zephyr.core.mobile.KernelKind?): RuntimeOptions = RuntimeOptions(
        dns = DnsConfig(settings.dns.fakeIp, settings.dns.nameservers, settings.dns.fallback, settings.dns.ipv6),
        tun = TunConfig(
            stack = when (settings.tun.stack) { TunStack.SYSTEM -> TunStackKind.SYSTEM; TunStack.GVISOR -> TunStackKind.GVISOR; TunStack.MIXED -> TunStackKind.MIXED },
            mtu = tunMtu(settings.tun.mtu), ipv6 = settings.tun.ipv6, strictRoute = settings.tun.strictRoute, fileDescriptor = tunFd,
        ),
        mode = when (mode) { ProxyMode.RULE -> CoreMode.RULE; ProxyMode.GLOBAL -> CoreMode.GLOBAL; ProxyMode.DIRECT -> CoreMode.DIRECT },
        controllerSocket = controllerSocket, findProcess = true, logLevel = LOG_LEVEL_DEFAULT, // §16.h
        localProxy = com.zephyr.core.mobile.LocalProxy(proxyPort(settings).toUShort(), proxyAuth(settings)),
        webrtcLeakProtection = settings.webrtcLeakProtection, // §28.c
        kernelHome = kernelHomeFor(controllerSocket), // §25.b/§25.g: GeoSite.dat there → geosite:cn DNS policy
        kernel = kernel,
    )

    /** §27.f: core answers kernel_unavailable / kernel_unsupported inside a MobileError message. */
    private inline fun <T> kernelCall(block: () -> T): T = try { block() } catch (e: MobileException) {
        SingboxErrors.fromCoreMessage(e.message ?: "")?.let { code -> throw ZephyrException(code, e.message ?: code.name) }
        throw ErrorMapping.exception(e)
    }

    /**
     * mihomo YAML for the active subscription with Zephyr's settings and the system TUN fd, or null when
     * there is nothing to run (no native core / no subscription). Control plane: unix socket only.
     */
    suspend fun runtimeConfig(tunFd: Int?, controllerSocket: String, settings: Settings, mode: ProxyMode): String? {
        val c = core ?: return null
        val id = refreshSubs().firstOrNull()?.id ?: return null
        val opts = runtimeOptions(tunFd, controllerSocket, settings, mode, null)
        droppedNodes = emptySet()
        return withContext(io) {
            // §27.f: core answers kernel_unavailable / kernel_unsupported inside a MobileError message (e.g. kernel = singbox).
            kernelCall { c.runtimeConfig(id, opts) }.also {
                // §23.c: tell the user's log which DNS/hosts/sniffer keys the subscription keeps (names only).
                runCatching { c.runtimeConfigNotes(id) }.getOrNull()?.takeIf { n -> n.isNotEmpty() }
                    ?.let { n -> android.util.Log.i("Zephyr", "runtime config keeps subscription keys: ${n.joinToString(", ")}") }
            }
        }
    }

    /**
     * What the sing-box bridge runs: [json] for `zs_start` / `zs_reload`, where its clash_api listens (§27.d) and the
     * nodes core left out (§27.e ①). The bridge publishes [controller] and [dropped] only once this config runs.
     */
    class SingboxConfig(val json: String, val controller: ControllerEndpoint, val dropped: Set<String> = emptySet())

    private val singboxResources = SingboxResources()

    /**
     * Contract §27.i / §27.j: sing-box JSON for [tunFd]. Order: `singboxResources` → fetch the bodies ([SingboxResources.gather],
     * cached by key for `intervalSecs` once core accepts them, mirror first, `url` as fallback) → `runtimeConfigForWith` → `cfg.files` written
     * atomically under [home] (sing-box's own persistent home_dir) before the caller starts or reloads. Null = no active
     * subscription. Resource URLs may hold a token: they are never logged.
     */
    suspend fun singboxRuntimeConfig(tunFd: Int?, settings: Settings, mode: ProxyMode, home: java.io.File): SingboxConfig? {
        val c = core ?: return null
        val id = refreshSubs().firstOrNull()?.id ?: return null
        // §16.i ④: downloads go through the mixed port that runs now; runtimeOptions below already records the pending one.
        val fetchVia = fetchOptions()
        val opts = runtimeOptions(tunFd, java.io.File(home, "controller.sock").path, settings, mode, com.zephyr.core.mobile.KernelKind.SINGBOX)
        return withContext(io) {
            val list = kernelCall { c.singboxResources(id, opts) }
            val got = singboxResources.gather(list) { url, max -> SubscriptionFetcher.fetchBytes(url, fetchVia, max) }
            val cfg = got.validate(onRetry = { e -> android.util.Log.w("Zephyr", "sing-box resources rejected by core (${(e as? ZephyrException)?.code}); retrying with the last good cached bodies") }) { bodies ->
                kernelCall { c.runtimeConfigForWith(id, opts, bodies) }
            }
            try { SingboxResources.writeFiles(home, cfg.files) } catch (e: java.io.IOException) {
                throw ZephyrException(ErrorCode.INTERNAL, "kernel files: ${e.message}")
            } catch (e: IllegalArgumentException) { throw ZephyrException(ErrorCode.INTERNAL, e.message ?: "kernel files") }
            cfg.notes.takeIf { it.isNotEmpty() }?.let { n -> android.util.Log.i("Zephyr", "sing-box config notes: ${n.joinToString("; ")}") }
            SingboxConfig(cfg.text, ControllerEndpoint(cfg.controller.unixPath, cfg.controller.tcp, cfg.controller.secret), cfg.dropped.map { it.name }.toSet())
        }
    }

    /**
     * Contract §20.c: copies geo data core already holds (geo/geosite.dat → GeoSite.dat, geo/geoip.dat → GeoIP.dat) into
     * the mihomo home dir when absent there; returns the names copied. Called before every `zm_start`; empty without a core.
     */
    suspend fun seedKernelGeodata(kernelHome: String): List<String> {
        val c = core ?: return emptyList()
        return withContext(io) { wrap { c.seedKernelGeodata(kernelHome) } }
    }

    // ── Loopback mixed port (§16.f E12): the user's "本地代理端口" when enabled, else a private port for service probes ──
    @Volatile private var activeProxyPort: Int = 0
    /** The auth mihomo was last configured with (null = none), so probes keep working across a credential reset. */
    @Volatile private var activeProxyAuth: String? = null

    /** §16.g ①: Keystore-sealed `zephyr:<24>`; null without a data dir (screenshots / JVM tests → [fallback]). */
    private val credentials: LocalProxyCredentialStore? = dataDir?.let { LocalProxyCredentialStore(java.io.File(it), runCatching { KeystoreSecretBox() }.getOrNull()) }

    override suspend fun localProxyCredential(): String {
        val st = credentials ?: return fallback.localProxyCredential()
        return withContext(io) { st.get() }
    }

    override suspend fun resetLocalProxyCredential(): String {
        val st = credentials ?: return fallback.resetLocalProxyCredential()
        val previous = withContext(io) { st.get() }
        val fresh = withContext(io) { st.reset() }
        val s = runCatching { fallback.settings().first() }.getOrNull()
        if (s != null && s.localProxyEnabled && s.localProxyAuth) {
            try { reloadIfRunning() } catch (t: Throwable) {
                withContext(io) { st.restore(previous) } // §16.b③: the running core still has the old one
                throw t
            }
        }
        return fresh
    }

    /**
     * §16.f E12: with 本地代理 on, the user's port and 需要密码 are honoured as set; with it off the port is a private
     * random one (20000–60000) that always requires the credential, used only by the app's own probes.
     */
    private fun proxyPort(settings: Settings): Int {
        val p = if (usesUserPort(settings)) settings.localProxyPort else privateProbePort()
        activeProxyPort = p
        return p
    }

    private suspend fun proxyAuth(settings: Settings): String? {
        val a = proxyAuthFor(settings, localProxyCredential())
        activeProxyAuth = a
        return a
    }

    /** A tunnel kernel is up: mihomo (`zm_running`) or sing-box (`zs_running`); both expose the loopback mixed port. */
    private fun kernelRunning(): Boolean =
        runCatching { Mihomo.running }.getOrDefault(false) || runCatching { Mihomo.singboxRunning }.getOrDefault(false)

    private fun privateProbePort(): Int {
        val f = dataDir?.let { java.io.File(it, "probe-port") }
        f?.takeIf { it.isFile }?.readText()?.trim()?.toIntOrNull()?.let { return it }
        val p = 20_000 + java.security.SecureRandom().nextInt(40_000)
        runCatching { f?.writeText(p.toString()) }
        return p
    }

    private var serviceRound = 0

    /**
     * Per-service reachability and exit IP (§14.z ①), through the tunnel's rules via the loopback port.
     * Only records results: it never switches anything (AI exits change only on user confirm, §14.y).
     */
    suspend fun probeServices(sceneIds: List<String>? = null) {
        val c = nodes() ?: return
        val port = activeProxyPort.takeIf { it > 0 && kernelRunning() } ?: return // mihomo or sing-box (§27.b mixed inbound)
        val auth = activeProxyAuth
        val ids = sceneIds ?: withContext(io) { wrap { c.scenes(clock()) } }.map { it.id }
        for (id in ids) withContext(io) {
            runCatching { c.sceneProbeTargets(id) }.getOrDefault(emptyList()).forEach { t ->
                val r = ProxyProbe.request(t.url, port, auth, method = "HEAD")
                runCatching { c.reportSceneService(id, t.appId, ProxyProbe.serviceOk(r), clock()) }
            }
            runCatching { c.sceneExitProbe(id) }.getOrNull()?.let { url ->
                ProxyProbe.request(url, port, auth)?.takeIf { it.status == 200 }?.let { r -> runCatching { c.reportSceneTrace(id, r.body, clock()) } }
            }
        }
        scenesBump.value++
    }

    private fun sub(s: com.zephyr.core.mobile.Subscription) = Subscription(
        id = s.id, name = s.name, url = s.url, nodeCount = s.nodeCount, usedBytes = s.usedBytes, totalBytes = s.totalBytes,
        remainingBytes = s.remainingBytes, expiresAt = s.expiresAt, updatedAt = s.updatedAt, autoUpdateHours = s.autoUpdateHours,
        lastDiff = s.lastDiff?.let(::diff),
    )

    private fun diff(d: com.zephyr.core.mobile.SubscriptionDiff) =
        SubscriptionDiff(d.addedNodes, d.removedNodes, d.ruleChanges, d.overridesKept, d.scenesRetested, d.contentChanged, d.isActive)

    private fun defaultName(p: String, isUrl: Boolean): String {
        if (!isUrl) return "本地配置"
        // §16.i ②: no name in the payload or the response → the URL's host.
        return runCatching { java.net.URI(p.trim()).host?.trim('[', ']') }.getOrNull()?.takeIf { it.isNotBlank() } ?: "新订阅"
    }

    // ── Live mihomo (scenes, policy groups, connections, mode, delay) ───────────────────────────────
    private val names = java.util.concurrent.ConcurrentHashMap<Long, String>()
    private val liveLatency = kotlinx.coroutines.flow.MutableSharedFlow<List<LatencyUpdate>>(extraBufferCapacity = 8)

    /** Emits whether the live controller is reachable; re-checked every few ticks. */
    private val liveFlag: Flow<Boolean> = flow { while (true) { emit(live() != null); delay(tick * 2) } }.distinctUntilChanged()

    /** [real] while mihomo runs, otherwise [mock] (debug) or [empty] (release). */
    private fun <T> switching(real: (LivePort) -> Flow<T>, mock: () -> Flow<T>, empty: T): Flow<T> =
        liveFlag.flatMapLatest { on -> live()?.takeIf { on }?.let(real) ?: if (mockData) mock() else flowOf(empty) }

    private fun <T> polling(r: LivePort, every: Long, read: (LivePort) -> T): Flow<T> = flow {
        while (true) { runCatching { read(r) }.onSuccess { emit(it) }; delay(every) }
    }.flowOn(io)

    private fun summary(name: String, type: String?, latency: Int?): NodeSummary {
        val id = LiveNames.idOf(name).also { names[it] = name }
        if (name == "DIRECT") return NodeSummary(id, "直连", "CN", protocol = "DIRECT")
        return NodeSummary(id = id, name = name, region = LiveNames.regionOf(name), protocol = type?.uppercase() ?: "", latencyMs = LatencyMapping.map(latency))
    }

    // ── Scenes (core-mobile owns pools, selection, exceptions; mihomo hot-switches) ─────────────────
    private val scenesBump = kotlinx.coroutines.flow.MutableStateFlow(0)

    /**
     * Set by the VPN layer while the embedded core runs: rebuilds the runtime config with the live tun fd
     * and calls `zm_reload`. Needed when a scene change / exception / override alters the config. With `onlyIfChanged`
     * (subscription updates) it skips `zm_reload` when the rebuilt config is the one the core runs.
     */
    @Volatile var reloader: (suspend (onlyIfChanged: Boolean) -> String?)? = null

    /** Reloads asked for while the tunnel was still connecting (§16.b ③ 连接中): applied once right after start. */
    private val pendingReload = PendingReload()
    /** Set by the VPN layer between building the runtime config and the core answering (§16.b ③ 连接中). */
    @Volatile var tunnelStarting: Boolean = false

    /**
     * §16.b ③: not running → nothing (the next start reads the new state); connecting → queued (merged, see
     * [flushPendingReload]); connected → rebuild + `zm_reload`. A config write failure maps like `Io`
     * (`storage_full` / `internal`), a failed `zm_reload` is `core_crashed`. Callers roll their change back on throw.
     */
    private suspend fun reloadIfRunning(onlyIfChanged: Boolean = false) {
        val r = reloader
        if (r == null) {
            val status = runCatching { fallback.connectionState().first().status }.getOrNull()
            if (tunnelStarting || status == com.zephyr.engine.ConnectionStatus.CONNECTING) pendingReload.add(onlyIfChanged)
            return
        }
        val err = try { r(onlyIfChanged) } catch (e: ZephyrException) { throw e } catch (e: MobileException) { throw ErrorMapping.exception(e) } catch (t: Throwable) { throw ErrorMapping.platformIo(t) }
        err?.let { throw ZephyrException(ErrorCode.CORE_CRASHED, it) }
    }

    /** Called by the VPN layer once the core runs: applies the reloads queued while connecting (at most one). */
    suspend fun flushPendingReload(force: Boolean = false) {
        val onlyIfChanged = pendingReload.take(force) ?: return
        runCatching { reloadIfRunning(onlyIfChanged) }.onFailure { android.util.Log.w("Zephyr", "queued reload failed: ${it.message}") }
    }

    /** Runs [reload]; when it throws, [undo] restores core state first (§16.b ③), then the error propagates. */
    private fun sceneSourceOf(c: MobileCore, sceneId: String): CoreSceneSource? =
        runCatching { c.scenes(clock()).firstOrNull { it.id == sceneId }?.source }.getOrNull()

    private fun rollbackPort(c: MobileCore) = object : SceneRollback.Port<CoreSceneSource> {
        override fun apply(sceneId: String, nodeId: ULong) { c.applySceneChange(sceneId, nodeId, clock()) }
        override fun clear(sceneId: String) { c.clearSceneSelection(sceneId) }
        override fun sourceQuiet(sceneId: String, source: CoreSceneSource) { c.setSceneSourceQuiet(sceneId, source) }
    }

    private suspend fun rollbackOnFailure(undo: () -> Unit, reload: suspend () -> Unit) {
        try { reload() } catch (t: Throwable) {
            withContext(io) { runCatching { undo() }.onFailure { android.util.Log.w("Zephyr", "rollback failed: ${it.message}") } }
            scenesBump.value++
            throw t
        }
    }

    // Issue #1: re-decides real vs. mock / empty whenever the node library changes (import / update / delete), not
    // only when the flow is first collected — Home no longer needs an app restart to show the imported scenes.
    override fun scenes(): Flow<List<Scene>> = libraryVersion.flatMapLatest {
        flow {
            val c = nodes()
            if (c == null) { emitAll(if (mockData) fallback.scenes() else flowOf(emptyList())); return@flow }
            // Re-read on every bump (apply/retest) and on a slow tick (selection, exits and latencies move underneath).
            emitAll(merge(scenesBump, flow { while (true) { delay(tick * 5); emit(0) } }).map {
                withContext(io) { wrap { c.scenes(clock()) } }.map(::scene)
            })
        }
    }.distinctUntilChanged()

    override suspend fun sceneCandidates(sceneId: String, region: String?): List<NodeSummary> {
        val c = nodes() ?: return if (mockData) fallback.sceneCandidates(sceneId, region) else emptyList()
        return withContext(io) { sceneCall(ErrorMapping.Call.SCENE_CANDIDATES) { c.sceneCandidates(sceneId, region, clock()) } }.map { row(it.row).copy(latencyMs = LatencyMapping.map(it.latencyMs)) }
    }

    override suspend fun previewSceneChange(sceneId: String, nodeId: NodeId): ExitChange {
        val c = nodes() ?: return if (mockData) fallback.previewSceneChange(sceneId, nodeId) else throw noSubscription()
        val x = withContext(io) { sceneCall { c.previewSceneChange(sceneId, nodeId.toULong()) } }
        return ExitChange(x.sceneId, x.fromRegion ?: "", x.fromIp, x.toRegion, x.toIp, x.affectedApps, x.unchangedApps)
    }

    override suspend fun applySceneChange(sceneId: String, nodeId: NodeId) {
        val c = nodes() ?: return if (mockData) fallback.applySceneChange(sceneId, nodeId) else throw noSubscription()
        val oldSource = withContext(io) { sceneSourceOf(c, sceneId) }
        val a = withContext(io) { sceneCall { c.applySceneChange(sceneId, nodeId.toULong(), clock()) } }
        val l = live()
        // #367 / #380: first selection (previous == null) clears back to 未选; either way the source goes back quietly.
        val undo = { SceneRollback.undo(rollbackPort(c), sceneId, a.previous, oldSource) }
        when {
            l == null -> reloadIfRunning() // not running: no-op; connecting: queued
            !a.needsReload -> rollbackOnFailure(undo) { withContext(io) { liveCall(ErrorMapping.Call.SELECT_IN_GROUP) { l.select(a.group, a.member) } } }
            else -> rollbackOnFailure(undo) { reloadIfRunning() }
        }
        scenesBump.value++
    }

    override suspend fun setSceneSource(sceneId: String, source: SceneSource): NodeSummary? {
        val c = nodes() ?: return if (mockData) fallback.setSceneSource(sceneId, source) else throw noSubscription()
        val src = when (source) { SceneSource.AUTO -> CoreSceneSource.AUTO; SceneSource.MANUAL -> CoreSceneSource.MANUAL; SceneSource.SUBSCRIPTION_GROUP -> CoreSceneSource.SUBSCRIPTION_GROUP }
        val oldSource = withContext(io) { sceneSourceOf(c, sceneId) }
        val a = withContext(io) { sceneCall { c.setSceneSource(sceneId, src, clock()) } }
        scenesBump.value++
        a ?: return null
        // Node first, then the source quietly: applySceneChange flips the source to manual, and setSceneSource(Auto)
        // would immediately switch nodes again.
        if (a.needsReload) rollbackOnFailure({ SceneRollback.undo(rollbackPort(c), sceneId, a.previous, oldSource) }) { reloadIfRunning() }
        else live()?.let { l -> withContext(io) { runCatching { l.select(a.group, a.member) } } }
        return withContext(io) { runCatching { c.scenes(clock()).firstOrNull { it.id == sceneId }?.selected?.let(::row) }.getOrNull() }
    }

    override suspend fun setSceneException(sceneId: String, appId: String, nodeId: NodeId?) {
        val c = nodes() ?: return if (mockData) fallback.setSceneException(sceneId, appId, nodeId) else throw noSubscription()
        val old = withContext(io) {
            runCatching { c.scenes(clock()).firstOrNull { it.id == sceneId }?.exceptions?.firstOrNull { it.appId == appId }?.node?.id }.getOrNull()
        }
        withContext(io) { sceneCall { c.setSceneException(sceneId, appId, nodeId?.toULong()) } }
        rollbackOnFailure({ c.setSceneException(sceneId, appId, old) }) { reloadIfRunning() }
        scenesBump.value++
    }

    override suspend fun previewSceneNodeFilter(sceneId: String, filter: SceneNodeFilter): NodeFilterPreview {
        val c = nodes() ?: return if (mockData) fallback.previewSceneNodeFilter(sceneId, filter) else throw noSubscription()
        val p = withContext(io) { sceneCall(ErrorMapping.Call.SET_SCENE_NODE_FILTER) { c.previewSceneNodeFilter(sceneId, coreFilter(filter), clock()) } }
        return NodeFilterPreview(
            matching = p.matching.toInt(), total = p.total.toInt(), poolMatching = p.poolMatching.toLong(), currentKept = p.currentKept,
            suggested = p.suggested?.let(::row),
            change = p.change?.let { x -> ExitChange(x.sceneId, x.fromRegion ?: "", x.fromIp, x.toRegion, x.toIp, x.affectedApps, x.unchangedApps) },
        )
    }

    override suspend fun setSceneNodeFilter(sceneId: String, filter: SceneNodeFilter?) {
        val c = nodes() ?: return if (mockData) fallback.setSceneNodeFilter(sceneId, filter) else throw noSubscription()
        val old = withContext(io) { runCatching { c.scenes(clock()).firstOrNull { it.id == sceneId }?.nodeFilter }.getOrNull() }
        withContext(io) { sceneCall(ErrorMapping.Call.SET_SCENE_NODE_FILTER) { c.setSceneNodeFilter(sceneId, filter?.let(::coreFilter)) } }
        // Hot-standby members of the scene group change with the filter; the current node does not (§15.h).
        rollbackOnFailure({ c.setSceneNodeFilter(sceneId, old) }) { reloadIfRunning() }
        scenesBump.value++
    }

    private fun coreFilter(f: SceneNodeFilter) = when (f) { SceneNodeFilter.UHD -> com.zephyr.core.mobile.SceneNodeFilter.UHD }

    /**
     * Contract §15.e: one latency freshness window for node rows, testedCount, today's fastest, the funnel and
     * scene scans = 设置 › 结果保留 (at least 1 h, same as iOS `latencyFreshMillis`; audit E36/E37/E26).
     */
    private suspend fun ttlMs(): Long =
        runCatching { settings().first().latencyTtlHours }.getOrDefault(24).coerceAtLeast(1) * 3_600_000L

    override suspend fun nodeFunnel(maxAgeMs: Long, thresholdMs: Int): NodeFunnel? {
        val c = nodes() ?: return if (mockData) fallback.nodeFunnel(maxAgeMs, thresholdMs) else null
        return withContext(io) {
            runCatching { c.nodeFunnel(clock(), maxAgeMs, thresholdMs) }.getOrNull()?.let {
                NodeFunnel(it.sourceCount.toInt(), it.poolSize.toLong(), it.tested.toLong(), it.reachable.toLong(), it.underThreshold.toLong(), it.thresholdMs)
            }
        }
    }

    /** Contract v0.7 §19.a: forwards core `sceneFunnel`; any error (SceneNotFound, library not loaded) → null. */
    override suspend fun sceneFunnel(sceneId: String, maxAgeMs: Long, thresholdMs: Int): NodeFunnel? {
        val c = nodes() ?: return if (mockData) fallback.sceneFunnel(sceneId, maxAgeMs, thresholdMs) else null
        return withContext(io) {
            runCatching { c.sceneFunnel(sceneId, clock(), maxAgeMs, thresholdMs) }.getOrNull()?.let {
                NodeFunnel(it.sourceCount.toInt(), it.poolSize.toLong(), it.tested.toLong(), it.reachable.toLong(), it.underThreshold.toLong(), it.thresholdMs)
            }
        }
    }

    /**
     * Contract §15.e: core's scene freshness window follows 设置 › 测速 › 结果保留 (process-local, re-sent on every change).
     * Audit E16: out-of-range values are rejected like iOS (port, TTL, auto-update, MTU 576…9000).
     * Audit E15: DNS / TUN stack / local-proxy / WebRTC (§28.d) changes rebuild the runtime config and hot-reload a running core.
     * A failed reload (§16.b③) restores the previous settings and rethrows, so the UI can say 未能应用更改.
     * MTU, IPv6 and excluded apps live on the VpnService.Builder and still apply on the next connect (same as iOS NE).
     */
    override suspend fun updateSettings(patch: Settings) {
        if (!isValid(patch)) throw ZephyrException(ErrorCode.INTERNAL, "invalid settings value")
        val old = runCatching { fallback.settings().first() }.getOrNull()
        fallback.updateSettings(patch)
        core?.let { c -> withContext(io) { runCatching { c.setLatencyTtlHours(patch.latencyTtlHours.coerceAtLeast(0).toUInt()) } } }
        val changedSubs = if (old != null && old.autoUpdateHours != patch.autoUpdateHours) applyAutoUpdateToAll(patch.autoUpdateHours) else emptyList()
        scenesBump.value++
        if (old != null && affectsRuntime(old, patch)) try { reloadIfRunning() } catch (t: Throwable) {
            // §16.b③: the running core keeps the old config, so the stored settings must say so too.
            fallback.updateSettings(old)
            if (changedSubs.isNotEmpty()) restoreAutoUpdate(changedSubs)
            core?.let { c -> withContext(io) { runCatching { c.setLatencyTtlHours(old.latencyTtlHours.coerceAtLeast(0).toUInt()) } } }
            scenesBump.value++
            throw t
        }
    }

    /**
     * §16.c / §16.g ②: 自动更新 is also the interval of every subscription. Each one with `autoUpdateHours > 0` takes the
     * new value; `0` (an import code's "manual") stays manual.
     */
    private suspend fun applyAutoUpdateToAll(hours: Int): List<Pair<String, Int>> {
        val c = core ?: return emptyList()
        val changed = withContext(io) {
            runCatching { c.subscriptions() }.getOrDefault(emptyList()).filter { it.autoUpdateHours > 0 && it.autoUpdateHours != hours }.mapNotNull { sub ->
                runCatching { c.setSubscriptionAutoUpdate(sub.id, hours) }
                    .onFailure { android.util.Log.w("Zephyr", "setSubscriptionAutoUpdate: ${it.message}") }
                    .map { sub.id to sub.autoUpdateHours }.getOrNull()
            }
        }
        runCatching { refreshSubs() }
        return changed
    }

    /** §16.b③ rollback: puts back each subscription's interval that [applyAutoUpdateToAll] changed. */
    private suspend fun restoreAutoUpdate(prev: List<Pair<String, Int>>) {
        val c = core ?: return
        withContext(io) { prev.forEach { (id, h) -> runCatching { c.setSubscriptionAutoUpdate(id, h) } } }
        runCatching { refreshSubs() }
    }

    /** §16.h: hot-changes mihomo's log level (log page debug segment). No-op while the core is not running. */
    override suspend fun setLogLevel(level: LogLevel) {
        val l = live() ?: return
        withContext(io) { runCatching { l.setLogLevel(level.name.lowercase()) } }
    }

    private val scan = kotlinx.coroutines.flow.MutableStateFlow<com.zephyr.engine.ScanProgress?>(null)
    override fun scanProgress(): Flow<com.zephyr.engine.ScanProgress?> =
        if (mockData) kotlinx.coroutines.flow.combine(scan, fallback.scanProgress()) { a, b -> a ?: b } else scan

    override suspend fun retestScene(sceneId: String): Scene {
        val c = nodes() ?: return if (mockData) fallback.retestScene(sceneId) else throw noSubscription()
        val raw = withContext(io) { wrap { c.scenes(clock()) } }.firstOrNull { it.id == sceneId } ?: throw ZephyrException(ErrorCode.SCENE_NOT_FOUND, sceneId)
        kotlinx.coroutines.coroutineScope {
            // Group test + service probe (tunnel up) run beside the pool scan; the row leaves "检测中" when both end.
            val l = live()
            if (l != null) launch {
                runCatching { withContext(io) { l.test(raw.group, LivePort.TEST_URL, 5_000) } }
                runCatching { probeServices(listOf(sceneId)) }
            }
            // §15.d/§15.e: re-measure the scene's region pool (same query as `available`), at most one 512 batch,
            // 64 at a time so the home row can show "正在检测 done/total". maxAge = the TTL: nodes tested within it are
            // skipped, never-tested ones come first, then stalest first (audit E26).
            if (raw.scanQuery.isNotEmpty() && scan.value == null) {
                val ttl = ttlMs()
                val ids = runCatching { withContext(io) { c.scanTargets(raw.scanQuery, 512u, clock(), ttl) } }.getOrDefault(emptyList())
                if (ids.isNotEmpty()) try {
                    var done = 0
                    scan.value = com.zephyr.engine.ScanProgress(0, ids.size)
                    ids.chunked(64).forEach { chunk ->
                        runCatching { testLatency(chunk.map { it.toLong() }) }
                        done += chunk.size
                        scan.value = com.zephyr.engine.ScanProgress(done, ids.size)
                    }
                } finally { scan.value = null }
            }
        }
        scenesBump.value++
        return withContext(io) { wrap { c.scenes(clock()) } }.firstOrNull { it.id == sceneId }?.let(::scene) ?: throw ZephyrException(ErrorCode.SCENE_NOT_FOUND, sceneId)
    }

    /** A scene's exit died and core switched it to the next hot-standby node (already applied in mihomo). */
    /** [now] = null: the exit is down but the scene is never switched automatically (AI), the user decides. */
    data class SceneFailoverEvent(val sceneId: String, val sceneName: String, val failed: String, val now: String?, val previous: NodeId?)
    private val failoverEvents = kotlinx.coroutines.flow.MutableSharedFlow<SceneFailoverEvent>(extraBufferCapacity = 8)
    val failovers: kotlinx.coroutines.flow.SharedFlow<SceneFailoverEvent> = failoverEvents

    /**
     * AI scenes whose exit is down and was already reported, keyed by scene → the node that failed. Same fault, same
     * node: told once (audit E24, iOS `FailoverState`); cleared when the exit answers again or the scene moves on.
     */
    private val warned = java.util.concurrent.ConcurrentHashMap<String, Long>()

    /**
     * One probe round (contract §14 场景自动切换): for every scene that owns traffic, test its mihomo group and
     * report whether the currently selected member answered. Name-agnostic: success is read off the group's own
     * `selected` member, so cross-subscription renames don't matter. Core decides (threshold/cooldown) and
     * returns a hot-standby switch, which we apply with selectInGroup — no reload, no dropped connections.
     *
     * Guards (audit E22, same as iOS `probeScenesOnce`):
     *  - no member of the group answered: the probe itself is broken (offline, probe URL blocked) — not reported;
     *  - the user picked another node while the probe ran: the result belongs to the old node — dropped;
     *  - selectInGroup failed: core's choice is rolled back to `previous` and nothing says "已切换".
     */
    /** [metered]: only the periodic service / exit probe honours 「仅 Wi‑Fi 测速」 (§16.c); failover probing never does. */
    suspend fun probeScenes(metered: Boolean = false): List<SceneFailoverEvent> {
        val c = nodes() ?: return emptyList()
        val l = live() ?: return emptyList()
        val scenes = withContext(io) { wrap { c.scenes(clock()) } }.filter { it.selected != null }
        if (scenes.isEmpty()) return emptyList()
        // Controller unreachable: skip the round rather than count a control-plane hiccup as node failures.
        val groups = withContext(io) { runCatching { l.groups() }.getOrNull() }?.associateBy { it.name } ?: return emptyList()
        val out = mutableListOf<SceneFailoverEvent>()
        for (sc in scenes) {
            val sel = groups[sc.group]?.selected ?: continue
            val nodeId = sc.selected?.id ?: continue
            val tested = withContext(io) { runCatching { l.test(sc.group, LivePort.TEST_URL, 5_000) }.getOrNull() } ?: continue
            if (tested.none { LatencyMapping.reachable(it.latencyMs) }) continue
            val ok = LatencyMapping.reachable(tested.firstOrNull { it.name == sel }?.latencyMs)
            val still = withContext(io) { runCatching { c.scenes(clock()) }.getOrNull() }?.firstOrNull { it.id == sc.id }?.selected?.id
            if (still != nodeId) continue
            if (sc.kind == CoreSceneKind.AI) {
                // Prototype rule: an AI exit IP only changes after the user confirms ("更改 GPT 和 Gemini 的出口 IP？"),
                // because AI services flag accounts whose IP jumps. So we never auto-switch AI; we only tell them, once.
                if (ok) warned.remove(sc.id)
                else if (warned.put(sc.id, nodeId.toLong()) != nodeId.toLong()) {
                    val e = SceneFailoverEvent(sc.id, sc.name, sel, null, null); out += e; failoverEvents.tryEmit(e)
                }
                continue
            }
            val f = withContext(io) { runCatching { c.reportSceneProbe(sc.id, ok, clock()) }.getOrNull() } ?: continue
            val moved = withContext(io) { runCatching { l.select(f.apply.group, f.apply.member) }.isSuccess }
            if (!moved) {
                // mihomo did not switch: undo core's choice so the UI never shows a node that isn't in use.
                f.apply.previous?.let { prev -> withContext(io) { runCatching { SceneRollback.undo(rollbackPort(c), sc.id, prev, sc.source) } } }
                scenesBump.value++
                continue
            }
            val e = SceneFailoverEvent(sc.id, sc.name, f.failed.name, f.apply.member, f.apply.previous?.toLong())
            out += e; failoverEvents.tryEmit(e)
        }
        if (out.isNotEmpty()) scenesBump.value++
        val wifiOnly = runCatching { settings().first().testOnWifiOnly }.getOrDefault(true)
        if (serviceRound++ % 10 == 0 && !(wifiOnly && metered)) runCatching { probeServices() }
        return out
    }

    private val retestAttempts = java.util.concurrent.ConcurrentHashMap<String, Long>()

    /**
     * Stale scenes re-test themselves while the tunnel runs (audit E28, iOS `retestStaleScenes`): a scene whose result
     * is older than 设置 › 结果保留 (or never tested) is re-tested through the VPN, at most once per 30 min per scene.
     * 「仅 Wi‑Fi 测速」: skipped while [metered]. Returns the scene ids it re-tested.
     */
    suspend fun retestStaleScenes(metered: Boolean): List<String> {
        nodes() ?: return emptyList()
        live() ?: return emptyList()
        val s = runCatching { settings().first() }.getOrNull() ?: return emptyList()
        if (s.testOnWifiOnly && metered) return emptyList()
        val now = clock()
        val list = runCatching { scenes().first() }.getOrDefault(emptyList())
        val due = SceneRetestPlanner.due(list, s.latencyTtlHours, connected = true, now = now, lastAttempt = retestAttempts)
        for (id in due) {
            retestAttempts[id] = now
            runCatching { retestScene(id) }
        }
        return due
    }

    private val unselected = NodeSummary(id = -1, name = "未选择", region = "", protocol = "")

    private fun scene(s: com.zephyr.core.mobile.Scene) = Scene(
        id = s.id,
        kind = when (s.kind) { CoreSceneKind.AI -> SceneKind.AI; CoreSceneKind.VIDEO -> SceneKind.VIDEO; CoreSceneKind.OTHER -> SceneKind.OTHER; CoreSceneKind.CUSTOM -> SceneKind.CUSTOM },
        name = s.name, available = s.available,
        selected = s.selected?.let { row(it).copy(latencyMs = LatencyMapping.map(s.selectedLatencyMs)) } ?: unselected,
        exitIp = s.exitIp,
        source = when (s.source) { CoreSceneSource.AUTO -> SceneSource.AUTO; CoreSceneSource.MANUAL -> SceneSource.MANUAL; CoreSceneSource.SUBSCRIPTION_GROUP -> SceneSource.SUBSCRIPTION_GROUP },
        testedAt = s.testedAt, note = s.note,
        exceptions = s.exceptions.mapNotNull { e -> e.node?.let { SceneException(e.app, row(it), e.appId) } },
        services = s.services.map { ServiceHealth(it.appId, it.name, it.ok, it.checkedAt) },
        nodeFilter = s.nodeFilter?.let { when (it) { com.zephyr.core.mobile.SceneNodeFilter.UHD -> SceneNodeFilter.UHD } },
    )

    private inline fun <T> sceneCall(call: ErrorMapping.Call = ErrorMapping.Call.OTHER, block: () -> T): T = wrap(call, block)

    override fun policyGroups(): Flow<List<PolicyGroup>> = switching({ r ->
        polling(r, tick * 3) { p -> p.groups().map { PolicyGroup(it.name, it.type, it.selected, it.memberCount, it.testedAt) } }.distinctUntilChanged()
    }, { fallback.policyGroups() }, emptyList())

    override suspend fun groupMembers(group: String, offset: Int, limit: Int): NodePage {
        val r = live() ?: return if (mockData) fallback.groupMembers(group, offset, limit) else NodePage(emptyList(), offset.toLong(), 0)
        return withContext(io) {
            val total = liveCall { r.groups() }.firstOrNull { it.name == group }?.memberCount ?: throw ZephyrException(ErrorCode.GROUP_NOT_FOUND, group)
            val rows = liveCall(ErrorMapping.Call.GROUP_MEMBERS) { r.members(group, offset, limit.coerceIn(0, 500)) }.map { summary(it.name, it.type, it.latencyMs) }
            NodePage(rows, offset.toLong(), total.toLong())
        }
    }

    override suspend fun selectInGroup(group: String, nodeId: NodeId) {
        val r = live() ?: return if (mockData) fallback.selectInGroup(group, nodeId) else throw notRunning()
        val name = names[nodeId] ?: throw ZephyrException(ErrorCode.NODE_NOT_FOUND, nodeId.toString())
        withContext(io) { liveCall(ErrorMapping.Call.SELECT_IN_GROUP) { r.select(group, name) } }
    }

    /** Global mode exit (contract §14.w): core picks the GLOBAL member, reload if new, then always select. */
    override suspend fun previewGlobalChange(nodeId: NodeId): ExitChange {
        val c = nodes() ?: return if (mockData) fallback.previewGlobalChange(nodeId) else throw noSubscription()
        val x = withContext(io) { sceneCall { c.previewGlobalChange(nodeId.toULong()) } }
        return ExitChange(null, x.fromRegion ?: "", x.fromIp, x.toRegion, x.toIp, x.affectedApps, x.unchangedApps)
    }

    override suspend fun setGlobalNode(id: NodeId): ExitChange {
        val c = nodes() ?: return if (mockData) fallback.setGlobalNode(id) else throw noSubscription()
        // Live group members carry negative name ids (LiveNames.idOf); the core addresses the GLOBAL exit by library row.
        if (id < 0) return setGlobalNode(libraryIdOf(names[id] ?: throw ZephyrException(ErrorCode.NODE_NOT_FOUND, id.toString())))
        val preview = runCatching { previewGlobalChange(id) }.getOrNull()
        val before = withContext(io) { runCatching { c.globalNode() }.getOrNull() }
        val a = withContext(io) { sceneCall { c.setGlobalNode(id.toULong()) } }
        globalId.value = id // audit E06: notification / tile read the global exit off ConnectionState
        val l = live()
        if (l == null) reloadIfRunning() // connecting: queued
        else rollbackOnFailure({
            (before ?: a.previous)?.let { c.setGlobalNode(it) }
            globalId.value = (before ?: a.previous)?.toLong()
        }) {
            // A reload renders a new sing-box controller secret (§27.d): select through the client live() gives now.
            val target = if (a.needsReload) { reloadIfRunning(); live() ?: l } else l
            withContext(io) { liveCall(ErrorMapping.Call.SELECT_IN_GROUP) { target.select(a.group, a.member) } }
        }
        return preview ?: ExitChange(null, "", null, "", null)
    }

    /** Library row id of a live member name (exact name match); node_not_found when the library has no such node. */
    private suspend fun libraryIdOf(name: String): NodeId {
        val q = queryNodes(name)
        if (q.total > 0) {
            val rows = nodeRows(q.token, 0, q.total.coerceAtMost(500).toInt()).rows
            rows.firstOrNull { it.name == name }?.let { return it.id }
        }
        throw ZephyrException(ErrorCode.NODE_NOT_FOUND, name)
    }

    /** Current global exit as a library row (null before the first choice). */
    suspend fun globalNode(): NodeSummary? {
        val c = nodes() ?: return null
        return withContext(io) { runCatching { c.globalNode()?.let { id -> row(c.nodeDetail(id).row) } }.getOrNull() }
    }

    override suspend fun node(id: NodeId): NodeDetail {
        val c = nodes() ?: return if (mockData) fallback.node(id) else throw noSubscription()
        val d = withContext(io) { wrap(ErrorMapping.Call.NODE_DETAIL) { c.nodeDetail(id.toULong()) } }
        return NodeDetail(row(d.row), d.server, d.port, d.subscription, d.extra, LatencyMapping.map(d.latencyMs), d.latencyAt)
    }

    /**
     * On-demand latency for library rows (§14.w): the runtime config only holds scene nodes, so rows are
     * tested through temporary outbounds (zm_url_test), never via the REST controller.
     */
    override suspend fun testLatency(ids: List<NodeId>) {
        val c = nodes() ?: return if (mockData) fallback.testLatency(ids) else Unit
        // §14.u: tunnel down → TCP handshake from the app process; UDP-based protocols get no target and stay untested.
        if (!Mihomo.running) {
            ids.chunked(512).forEach { chunk ->
                val targets = withContext(io) { wrap { c.tcpPingTargets(chunk.map { it.toULong() }) } }
                if (targets.isEmpty()) return@forEach
                val now = clock()
                val res = TcpPinger.pingAll(targets.map { Triple(it.id.toLong(), it.host, it.port.toInt()) }, tcpPing)
                withContext(io) { wrap { c.recordLatencies(res.map { (id, ms) -> com.zephyr.core.mobile.LatencySample(id.toULong(), ms, now) }) } }
                liveLatency.tryEmit(res.map { (id, ms) -> LatencyUpdate(id, ms, now) })
            }
            return
        }
        ids.chunked(512).forEach { chunk ->
            val res = withContext(io) {
                val batch = wrap { c.latencyTestBatch(chunk.map { it.toULong() }) }
                val out = Mihomo.urlTest(batch, LivePort.TEST_URL, 5_000, 32) ?: return@withContext emptyList()
                if (out.contains("\"error\"")) emptyList() else wrap { c.recordUrlTest(out, clock()) }
            }
            if (res.isNotEmpty()) liveLatency.tryEmit(res.map { LatencyUpdate(it.id.toLong(), it.ms, clock()) })
        }
    }

    // ── §24 unlock check ─────────────────────────────────────────────────────────────────────────────
    override fun unlockAvailable(): Boolean =
        if (core != null) runCatching { probeHost.available }.getOrDefault(false) else mockData && fallback.unlockAvailable()

    private val unlockSpecs: List<UnlockSpec> by lazy {
        runCatching { com.zephyr.core.mobile.unlockCatalog().map(UnlockMapping::spec) }.getOrDefault(emptyList())
    }

    override suspend fun unlockCatalog(): List<UnlockSpec> {
        if (core == null) return if (mockData) fallback.unlockCatalog() else emptyList()
        return withContext(io) { unlockSpecs }
    }

    override suspend fun unlockResults(id: NodeId): List<UnlockResult> {
        val c = core ?: return if (mockData) fallback.unlockResults(id) else emptyList()
        if (id < 0) return emptyList()
        return withContext(io) { savedUnlock(c, id) }
    }

    private fun savedUnlock(c: MobileCore, id: NodeId): List<UnlockResult> =
        runCatching { c.unlockResults(id.toULong(), UnlockMapping.MAX_AGE_MS).map(UnlockMapping::result) }.getOrDefault(emptyList())

    /**
     * §24.c platform flow: `unlockProbeDefinition` → listener open (VPN service's process) → `UnlockRunner.run` on an
     * IO thread of the app process → `recordUnlock` → listener close in `finally`. Cancelling the caller cancels the
     * runner; a runner is used once.
     */
    override suspend fun runUnlock(id: NodeId, ids: List<String>): List<UnlockResult> {
        val c = core ?: return if (mockData) fallback.runUnlock(id, ids) else throw noSubscription()
        if (id < 0) throw ZephyrException(ErrorCode.NODE_NOT_FOUND, "not a library node")
        if (!probeHost.available) throw ZephyrException(ErrorCode.INTERNAL, "probe listener unavailable")
        val def = withContext(io) { wrap(ErrorMapping.Call.NODE_DETAIL) { c.unlockProbeDefinition(id.toULong()) } }
        val listener = withContext(io) { probeHost.open(def, UnlockMapping.IDLE_MS) }
        try {
            val runner = withContext(io) { com.zephyr.core.mobile.UnlockRunner() }
            val fresh = try {
                kotlinx.coroutines.coroutineScope {
                    val work = async(io) { wrap { runner.run(listener.proxyUrl(), ids, 0u) } }
                    try { work.await() } catch (e: kotlinx.coroutines.CancellationException) { runner.cancel(); throw e }
                }
            } finally {
                runner.close()
            }
            return withContext(io) {
                val mapped = fresh.map(UnlockMapping::result)
                val all = if (ids.isEmpty()) mapped else UnlockResults.merge(savedUnlock(c, id), mapped, unlockSpecs)
                wrap { c.recordUnlock(id.toULong(), all.map(UnlockMapping::toCore), clock()) }
                all
            }
        } finally {
            withContext(kotlinx.coroutines.NonCancellable + io) { probeHost.close(listener.id) }
        }
    }

    /**
     * App-side lines for the logs page (issue #1): why a connect failed, written by the VPN layer. Kept for late
     * subscribers (the page is usually opened after the failure).
     */
    private val appLogs = kotlinx.coroutines.flow.MutableSharedFlow<LogLine>(replay = APP_LOG_REPLAY, extraBufferCapacity = APP_LOG_REPLAY)

    /** Adds one line to the logs page stream (not the mihomo ring buffer). */
    fun appLog(level: LogLevel, message: String) { appLogs.tryEmit(LogLine(clock(), level, message)) }

    /**
     * mihomo log ring buffer, 1 Hz increments whenever the library is loaded (§14.w logs) — issue #1: also before
     * zm_start / after a failed start, so the reason a start failed is visible — merged with [appLog] lines.
     */
    override fun logs(minLevel: LogLevel): Flow<LogLine> = merge(appLogs.filter { it.level >= minLevel }, coreLogs(minLevel))

    private fun coreLogs(minLevel: LogLevel): Flow<LogLine> =
        if (mockData && !Mihomo.available) fallback.logs(minLevel)
        else flow {
            var since = 0L
            while (true) {
                if (Mihomo.available) {
                    val raw = withContext(io) { Mihomo.logs(since, minLevel.name.lowercase(), 200) }
                    if (raw != null) {
                        val o = LogsJson.parse(raw)
                        if (o.seq < since) since = 0 // core restarted: sequence went back
                        o.lines.forEach { emit(it) }
                        since = maxOf(since, o.seq)
                    }
                }
                delay(tick)
            }
        }

    /**
     * The subscription's `MATCH` target as the core's rule set holds it (computed from the active subscription, before
     * any scene rewrites the runtime config). Read by testing a name no rule can match: only an answer from the final
     * rule (no layer) counts.
     */
    override suspend fun finalPolicy(): String? {
        val c = rules() ?: return if (mockData) fallback.finalPolicy() else null
        return withContext(io) { runCatching { c.testRule(FINAL_PROBE) }.getOrNull() }?.takeIf { it.layerIndex == null }?.policy?.takeIf { it.isNotBlank() }
    }

    override suspend fun testGroup(group: String) {
        val r = live() ?: return if (mockData) fallback.testGroup(group) else throw notRunning()
        val res = withContext(io) { liveCall(ErrorMapping.Call.TEST_GROUP) { r.test(group, LivePort.TEST_URL, 5_000) } }
        val now = clock()
        liveLatency.tryEmit(res.mapNotNull { r0 -> r0.latencyMs?.let { ms -> LatencyUpdate(LiveNames.idOf(r0.name).also { id -> names[id] = r0.name }, ms, now) } })
    }

    override fun latencyUpdates(): Flow<List<LatencyUpdate>> = merge(fallback.latencyUpdates(), liveLatency)

    override suspend fun setMode(mode: ProxyMode) {
        live()?.let { r -> withContext(io) { liveCall { r.setMode(mode.name.lowercase()) } } }
        fallback.setMode(mode)
        // Audit E06: the mode survives a process restart (START_STICKY / always-on bring the tunnel back in it).
        modeState.value = mode
        modeFile?.let { f -> withContext(io) { runCatching { f.parentFile?.mkdirs(); f.writeText(mode.name) } } }
    }

    override fun traffic(): Flow<TrafficSample> = switching({ _ ->
        flow {
            while (true) {
                Mihomo.traffic()?.let { t ->
                    val now = clock(); usage.record(t.upTotal + t.downTotal, now)
                    val s = TrafficSample(now, t.upBps, t.downBps); trafficHistory.record(s); emit(s)
                }
                delay(tick)
            }
        }.flowOn(io)
    }, { fallback.traffic() }, TrafficSample(0, 0, 0))

    private fun conn(c: LivePort.Conn) = ConnectionInfo(
        id = c.id, host = c.host, app = c.app, scene = c.scene, node = if (c.node == "DIRECT") "直连" else c.node,
        upBytes = c.up, downBytes = c.down, startedAt = c.startedAt,
    )

    override fun activeConnections(): Flow<List<ConnectionInfo>> =
        switching({ r -> polling(r, tick) { it.connections(200).map(::conn) } }, { fallback.activeConnections() }, emptyList())

    override suspend fun closeConnection(id: String) { live()?.let { r -> withContext(io) { liveCall { r.close(id) } } } ?: fallback.closeConnection(id) }
    override suspend fun closeAll() { live()?.let { r -> withContext(io) { liveCall { r.closeAll() } } } ?: fallback.closeAll() }

    override fun recentHosts(limit: Int): Flow<List<ConnectionInfo>> = switching({ r ->
        polling(r, tick) { p ->
            p.hosts(limit.coerceIn(0, 50)).map { h ->
                // ConnectionInfo is the contract's row type for "最近连接"; total bytes go in downBytes.
                ConnectionInfo(id = h.host, host = h.host, scene = h.scene, node = if (h.node == "DIRECT") "直连" else h.node, upBytes = 0, downBytes = h.totalBytes, startedAt = h.lastSeenAt)
            }
        }
    }, { fallback.recentHosts(limit) }, emptyList())

    override suspend fun connectionTrace(host: String): ConnectionTrace {
        val r = live() ?: return if (mockData) fallback.connectionTrace(host) else throw ZephyrException(ErrorCode.NOT_RUNNING, "trace needs a running core")
        val t = withContext(io) { liveCall(ErrorMapping.Call.CONNECTION_TRACE) { r.trace(host) } }
        val direct = t.node == "DIRECT"
        return ConnectionTrace(
            host = t.host, lastSeenAt = t.lastSeenAt, connections = t.connections, totalBytes = t.totalBytes, rule = t.rule,
            scene = t.scene, node = if (direct) null else summary(t.node, null, null),
            via = t.chain.drop(1).dropLast(1).takeIf { it.isNotEmpty() }?.joinToString(" · "),
        )
    }

    override suspend fun overrideHost(host: String, target: TraceTarget, sceneId: String?, persistent: Boolean) {
        val c = core ?: return if (mockData) fallback.overrideHost(host, target, sceneId, persistent) else throw noCore()
        val t = when (target) { TraceTarget.UNCHANGED -> CoreTraceTarget.UNCHANGED; TraceTarget.DIRECT -> CoreTraceTarget.DIRECT; TraceTarget.SCENE -> CoreTraceTarget.SCENE }
        val old = withContext(io) { runCatching { c.hostOverride(host) }.getOrNull() }
        withContext(io) { sceneCall(ErrorMapping.Call.OVERRIDE_HOST) { c.overrideHost(host, t, sceneId, persistent) } }
        rollbackOnFailure({
            if (old != null) c.overrideHost(old.host, old.target, old.sceneId, old.persistent)
            else c.overrideHost(host, CoreTraceTarget.UNCHANGED, null, persistent)
        }) { reloadIfRunning() }
    }

    private inline fun <T> liveCall(call: ErrorMapping.Call = ErrorMapping.Call.OTHER, block: () -> T): T = wrap(call, block)

    // ── Nodes ──────────────────────────────────────────────────────────────────────────────────────
    override suspend fun nodeIndex(): NodeIndex {
        val c = nodes() ?: return if (mockData) fallback.nodeIndex() else NodeIndex(0, emptyList(), 0)
        val ttl = ttlMs()
        val tested = withContext(io) { runCatching { c.testedCount(clock(), ttl).toLong() }.getOrDefault(0L) }
        val idx = withContext(io) { wrap(ErrorMapping.Call.NODE_INDEX) { rebuildOnCorrupt(c) { c.nodeIndex() } } }
        // Contract §18.a: one extra nodeFunnel with the same freshness window; its failure only drops the sentence's
        // reachable part (null), it never fails the index. thresholdMs does not affect `reachable`.
        val funnel = withContext(io) { runCatching { c.nodeFunnel(clock(), ttl, REACHABLE_THRESHOLD_MS) }.getOrNull() }
        return NodeIndex(
            idx.total.toLong(), idx.sections.map(::section), tested,
            reachableCount = funnel?.reachable?.toLong(), funnelTested = funnel?.tested?.toLong(),
        )
    }

    private val queries = java.util.concurrent.ConcurrentHashMap<Long, String>()
    private val remapped = java.util.concurrent.ConcurrentHashMap<Long, Long>()

    override suspend fun queryNodes(query: String): NodeQueryResult {
        val c = nodes() ?: return if (mockData) fallback.queryNodes(query) else NodeQueryResult(query, 0, emptyList(), emptyList(), 0, 0)
        return withContext(io) {
            wrap { c.queryNodes(query) }.also { queries[it.token.toLong()] = query }.let {
                NodeQueryResult(it.query, it.total.toLong(), it.sections.map(::section), it.highlights, it.tookMicros.toLong(), it.token.toLong())
            }
        }
    }

    override suspend fun nodeRows(token: Long, offset: Long, limit: Int): NodePage {
        val c = nodes() ?: return if (mockData) fallback.nodeRows(token, offset, limit) else NodePage(emptyList(), offset, 0)
        val ttl = ttlMs()
        return withContext(io) {
            val t = remapped[token] ?: token
            val p = try { c.nodeRows(t.toULong(), offset.toULong(), limit.toUInt()) } catch (e: MobileException.StaleToken) {
                // Store was rebuilt under the list (subscription update): re-run the same query once, keep scrolling.
                val q = queries[token] ?: throw ZephyrException(ErrorCode.STALE_TOKEN, e.message ?: "stale")
                val fresh = wrap { c.queryNodes(q) }.token.toLong()
                queries[fresh] = q; remapped[token] = fresh
                wrap { c.nodeRows(fresh.toULong(), offset.toULong(), limit.toUInt()) }
            } catch (e: MobileException) { wrap { throw e } }
            // §5 / scale-architecture: rows carry the cached latency (within the TTL, -1 = timeout), so tested nodes
            // keep their reading across restarts and are not re-tested on settle (audit E37, same as iOS).
            val lat = runCatching { c.cachedLatencies(p.rows.map { it.id }, clock(), ttl) }.getOrNull()
            NodePage(p.rows.mapIndexed { i, r -> row(r).copy(latencyMs = LatencyMapping.map(lat?.getOrNull(i))) }, p.offset.toLong(), p.total.toLong())
        }
    }

    // ── Rules ──────────────────────────────────────────────────────────────────────────────────────
    override suspend fun ruleStats(): RuleStats {
        val c = rules() ?: return if (mockData) fallback.ruleStats() else RuleStats(0, emptyList(), compiled = false, diskBytes = 0)
        return withContext(io) {
            wrap(ErrorMapping.Call.RULE_STATS) { rebuildOnCorrupt(c) { c.ruleStats() } }.let { s ->
                RuleStats(
                    total = s.total.toLong(),
                    layers = s.layers.map { RuleLayer(it.index.toInt(), kind(it.kind), it.name, it.count.toLong(), it.note) },
                    compiled = true,
                    diskBytes = s.diskBytes.toLong(),
                )
            }
        }
    }

    override suspend fun testRule(input: String): RuleTrace {
        val c = rules() ?: return if (mockData) fallback.testRule(input) else throw noSubscription()
        val t = withContext(io) { wrap(ErrorMapping.Call.TEST_RULE) { c.testRule(input) } }
        // Scene/exit enrichment is a UI concern the core doesn't own: resolve the policy against live scenes.
        val scene = scenes().first().firstOrNull { it.name.equals(t.policy, ignoreCase = true) || it.id.equals(t.policy, ignoreCase = true) }
        return RuleTrace(
            input = t.input, isIp = t.isIp, layerIndex = t.layerIndex?.toInt(), rule = t.rule,
            ruleNo = t.ruleNo?.toLong(), policy = t.policy, scene = scene, exitIp = null, tookMicros = t.tookMicros.toLong(),
        )
    }

    // ── Mapping ────────────────────────────────────────────────────────────────────────────────────
    private fun section(s: CoreSection) = RegionSection(s.region, regionName(s.region), s.count.toLong(), s.rowOffset.toLong())

    private fun row(r: CoreRow) = NodeSummary(
        id = r.id.toLong(), name = r.name, region = r.region, city = r.city, carrier = r.carrier,
        tag = r.tag, protocol = r.protocol, multiplier = r.multiplier,
    )

    private fun kind(k: CoreLayerKind) = when (k) {
        CoreLayerKind.OVERRIDE -> LayerKind.OVERRIDE
        CoreLayerKind.SUBSCRIPTION -> LayerKind.SUBSCRIPTION
        CoreLayerKind.DOMAIN -> LayerKind.DOMAIN
        CoreLayerKind.IP -> LayerKind.IP
    }

    /** Core call → §16.b ① code ([ErrorMapping], call-site overrides by [call]). */
    private inline fun <T> wrap(call: ErrorMapping.Call = ErrorMapping.Call.OTHER, block: () -> T): T = try { block() } catch (e: MobileException) {
        throw ErrorMapping.exception(e, call)
    }

    // ── Connection: the VPN service drives it; a failed start is surfaced instead of a fake "已连接" ─────
    private val connectError = kotlinx.coroutines.flow.MutableStateFlow<ZephyrError?>(null)

    private val modeFile = dataDir?.let { java.io.File(it, "mode") }
    private val modeState = kotlinx.coroutines.flow.MutableStateFlow(
        modeFile?.takeIf { it.isFile }?.let { f -> runCatching { ProxyMode.valueOf(f.readText().trim()) }.getOrNull() },
    )
    /** Core's own global exit (audit E06); null until read or chosen. */
    private val globalId = kotlinx.coroutines.flow.MutableStateFlow<NodeId?>(null)
    /** Real network the platform layer observes (audit E08); null = unknown. */
    private val networkState = kotlinx.coroutines.flow.MutableStateFlow<NetworkInfo?>(null)

    /** Set by the platform layer from its ConnectivityManager callback. */
    fun setNetwork(info: NetworkInfo?) { networkState.value = info }

    override fun connectionState(): Flow<com.zephyr.engine.ConnectionState> =
        kotlinx.coroutines.flow.combine(fallback.connectionState(), connectError, modeState, globalId, networkState) { c, e, m, g, n ->
            val base = c.copy(
                mode = m ?: c.mode,
                // Release never shows the mock's global exit or its「家」Wi‑Fi (audit E06 / E08).
                globalNodeId = g ?: if (mockData) c.globalNodeId else null,
                network = n ?: if (mockData) c.network else null,
            )
            if (e != null && c.status == com.zephyr.engine.ConnectionStatus.DISCONNECTED) base.copy(status = com.zephyr.engine.ConnectionStatus.FAILED, error = e) else base
        }.onStart { if (globalId.value == null) globalNode()?.let { globalId.value = it.id } }

    override suspend fun connect() { connectError.value = null; fallback.connect() }
    override suspend fun disconnect() { fallback.disconnect() }

    /** Called by the VPN service when the tunnel could not start (no core, no subscription, mihomo error). */
    suspend fun reportConnectFailure(error: ZephyrError) { fallback.disconnect(); connectError.value = error }

    private fun notRunning() = ZephyrException(ErrorCode.NOT_RUNNING, "core not running")
    private fun noCore() = ZephyrException(ErrorCode.CORE_CRASHED, "native core not packaged")
    private fun noSubscription() = ZephyrException(ErrorCode.SUBSCRIPTION_NOT_FOUND, "no subscription imported yet")

    // ── Release must never show synthetic numbers (review P0-1) ──────────────────────────────────
    override suspend fun recentTraffic(seconds: Int): List<TrafficSample> =
        if (mockData) fallback.recentTraffic(seconds) else if (live() != null) trafficHistory.recent(seconds, clock()) else emptyList()

    /** What the live sampler in [traffic] read; real samples only, so release shows nothing synthetic (P0-1). */
    private val trafficHistory = TrafficHistory()

    private val usage = UsageLedger(dataDir?.let { java.io.File(it, "usage.json") })

    /** Today's usage from the ledger the traffic sampler keeps while the tunnel runs (§2, §14.w). */
    override suspend fun usageToday(): UsageSummary {
        val c = core
        val empty = UsageSummary(0, 0, 0, null, List(24) { 0L })
        if (c == null) return if (mockData) fallback.usageToday() else empty
        // Issue #1: an empty ledger is the real answer whenever the native core is loaded ("nothing yet today");
        // the mock numbers only stand in for demo mode (mockData with a native core = demo, see useMockData).
        if (usage.state.lastAt == 0L) return if (mockData) fallback.usageToday() else empty
        val now = clock()
        val u = usage.today(now)
        val regions = runCatching {
            val sc = scenes().first().mapNotNull { it.selected.takeIf { n -> n.id >= 0 }?.region }
            (sc + listOfNotNull(globalNode()?.region)).toSet().size
        }.getOrDefault(0)
        val ttl = ttlMs()
        val fastest = withContext(io) { runCatching { c.fastestNodes("", 1u, now, ttl).firstOrNull()?.latencyMs?.takeIf { it >= 0 } }.getOrNull() }
        return UsageSummary(u.hourly.sum(), regions, u.onlineMs, fastest, u.hourly)
    }

    /** The embedded core (re)started: its counters begin at zero again (audit E39, same as iOS `tunnelStarted`). */
    fun tunnelStarted() { usage.tunnelStarted(); trafficHistory.clear() }

    /** Flushes the usage ledger (VPN stop / process trim). */
    fun flushUsage() = usage.save(clock())

    override suspend fun storage(): StorageInfo {
        val c = core ?: return if (mockData) fallback.storage() else StorageInfo(0, 0, freeBytes())
        val s = withContext(io) { wrap { c.storageInfo() } }
        return StorageInfo(s.nodesBytes, s.rulesBytes, freeBytes())
    }

    private fun freeBytes(): Long = dataDir?.let { java.io.File(it).usableSpace } ?: 0L

    override suspend fun commandSuggestions(input: String): List<CommandSuggestion> =
        if (mockData) fallback.commandSuggestions(input) else emptyList() // UI plans commands itself (CommandPlanner)

    companion object {
        /** Lines of [appLog] a late logs-page subscriber still sees. */
        const val APP_LOG_REPLAY = 50

        /**
         * Issue #1 (S25 Ultra, comment 7152702939): the mock catalogue is only for builds that cannot show real data —
         * a debug build whose native libraries are missing / failed to load — or the explicit demo mode. A debug build
         * on a real device with the cores packaged shows the real (possibly empty) store; release never mocks.
         */
        fun useMockData(debug: Boolean, demo: Boolean, nativeLoaded: Boolean): Boolean = demo || (debug && !nativeLoaded)

        /**
         * Contract §25.f / §25.g: `RuntimeOptions.kernelHome` = the mihomo home (`zm_start`'s home_dir), i.e. the controller
         * socket's directory, where `prepareGeodata` puts GeoSite.dat before any config is written. Null for a bare name.
         */
        fun kernelHomeFor(controllerSocket: String): String? = java.io.File(controllerSocket).parentFile?.path

        /** Contract §18.a: `latency.threshold-slow`; does not change `reachable`. */
        const val REACHABLE_THRESHOLD_MS = 200

        /** Contract §16.c: MTU 1280–9000 (core and the iOS tunnel clamp at 1280 too). */
        val MTU_RANGE = SettingsCodec.MTU_RANGE

        /** Issue #1: the MTU both the VpnService builder and the mihomo tun block get (core alone clamps to 65535). */
        fun tunMtu(mtu: Int): Int = mtu.coerceIn(MTU_RANGE)

        /** §16.c: 本地代理端口 1024–65535; anything else is rejected on save. */
        val LOCAL_PROXY_PORTS = SettingsCodec.LOCAL_PROXY_PORTS

        fun usesUserPort(s: Settings): Boolean = s.localProxyEnabled && s.localProxyPort in LOCAL_PROXY_PORTS

        /** §16.f E12: mixed-port auth — none only when the user's own port is on with 需要密码 off. */
        fun proxyAuthFor(s: Settings, credential: String): String? = if (usesUserPort(s) && !s.localProxyAuth) null else credential

        /** §16.c ranges and option sets (port, TTL 6/12/24/72, auto-update 6/12/24/48, MTU, trusted Wi‑Fi). */
        fun isValid(s: Settings): Boolean = SettingsCodec.isValid(s)

        /** Brings a stored (possibly older-version) settings blob back into range, field by field (§16.c E42). */
        fun sanitized(s: Settings): Settings = SettingsCodec.sanitized(s)

        /** Fields that end up in the mihomo runtime config (audit E15; iOS `affectsRuntime`). */
        fun affectsRuntime(a: Settings, b: Settings): Boolean =
            a.dns != b.dns || a.tun.stack != b.tun.stack || a.tun.strictRoute != b.tun.strictRoute ||
                a.localProxyEnabled != b.localProxyEnabled || a.localProxyPort != b.localProxyPort || a.localProxyAuth != b.localProxyAuth ||
                a.webrtcLeakProtection != b.webrtcLeakProtection // §28.d: hot reload, like dns

        const val GLOBAL = "GLOBAL"
        /** A name no subscription rule matches (`.invalid` is reserved, RFC 2606), so [finalPolicy] reads the MATCH rule. */
        const val FINAL_PROBE = "zephyr-final-probe.invalid"

        /** §16.h: mihomo starts at info, the log page's default segment; debug only while that segment is open. */
        const val LOG_LEVEL_DEFAULT = "info"
        private val NAMES: Map<String, String> = MockCatalog.REGIONS.associate { it.code to it.name }
        fun regionName(code: String): String = NAMES[code] ?: code
    }
}
