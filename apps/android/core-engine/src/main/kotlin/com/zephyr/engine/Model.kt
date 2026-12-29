package com.zephyr.engine

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable

/*
 * Kotlin mirror of contract/zephyr-engine.md v0.
 * Units: time = epoch millis, rates = bytes/s, traffic = bytes, latency = ms (null = untested, -1 = timeout).
 * Serial names follow the contract's snake_case.
 */

typealias NodeId = Long

const val LATENCY_TIMEOUT: Int = -1

// ── 1. Connection ───────────────────────────────────────────────────────────

@Serializable
enum class ConnectionStatus {
    @SerialName("disconnected") DISCONNECTED,
    @SerialName("connecting") CONNECTING,
    @SerialName("connected") CONNECTED,
    @SerialName("disconnecting") DISCONNECTING,
    @SerialName("failed") FAILED;

    val isActive: Boolean get() = this == CONNECTED || this == CONNECTING
}

@Serializable
enum class ProxyMode {
    @SerialName("rule") RULE,
    @SerialName("global") GLOBAL,
    @SerialName("direct") DIRECT,
}

@Serializable
enum class NetworkKind {
    @SerialName("wifi") WIFI,
    @SerialName("cellular") CELLULAR,
    @SerialName("ethernet") ETHERNET,
    @SerialName("other") OTHER,
}

@Serializable
data class NetworkInfo(val kind: NetworkKind, val name: String? = null, val trusted: Boolean = false)

@Serializable
data class ConnectionState(
    val status: ConnectionStatus = ConnectionStatus.DISCONNECTED,
    val mode: ProxyMode = ProxyMode.RULE,
    val since: Long? = null,
    val globalNodeId: NodeId? = null,
    val network: NetworkInfo? = null,
    val error: ZephyrError? = null,
)

// ── 2. Traffic ──────────────────────────────────────────────────────────────

@Serializable
data class TrafficSample(val at: Long, val upBps: Long, val downBps: Long)

@Serializable
data class UsageSummary(
    val todayBytes: Long,
    val regionsToday: Int,
    val onlineMillisToday: Long,
    val fastestLatencyMs: Int?,
    val hourly: List<Long>,
)

// ── 3. Scenes ───────────────────────────────────────────────────────────────

@Serializable
enum class SceneKind {
    @SerialName("ai") AI,
    @SerialName("video") VIDEO,
    @SerialName("other") OTHER,
    @SerialName("custom") CUSTOM,
}

@Serializable
enum class SceneSource {
    @SerialName("auto") AUTO,
    @SerialName("manual") MANUAL,
    @SerialName("subscription_group") SUBSCRIPTION_GROUP,
}

@Serializable
data class SceneException(val app: String, val node: NodeSummary, val appId: String = app.lowercase())

@Serializable
data class Scene(
    val id: String,
    val kind: SceneKind,
    val name: String,
    val available: Int,
    val selected: NodeSummary,
    val exitIp: String? = null,
    val source: SceneSource = SceneSource.AUTO,
    val testedAt: Long? = null,
    val note: String? = null,
    val exceptions: List<SceneException> = emptyList(),
    /** §14.z ①: per-service reachability ("Claude 不可用 / GPT、Gemini 正常"); empty = no service line. */
    val services: List<ServiceHealth> = emptyList(),
    /** §15.h: candidate filter ("视频只用 4K 节点"); null = all nodes. Pushed with every scenes() refresh. */
    val nodeFilter: SceneNodeFilter? = null,
)

/** Contract §15.h allowed filters (only UHD for now). */
@Serializable
enum class SceneNodeFilter { @SerialName("uhd") UHD }

/**
 * §15.h previewSceneNodeFilter: "{total} 个中 {matching} 个支持 4K". [poolMatching] = 0 means the region has no
 * 4K node at all (set would fail); [suggested]/[change] are filled only when the current node does not qualify.
 */
@Serializable
data class NodeFilterPreview(
    val matching: Int,
    val total: Int,
    val poolMatching: Long,
    val currentKept: Boolean,
    val suggested: NodeSummary?,
    val change: ExitChange?,
)

/**
 * Contract §15.c `nodeFunnel`: per node only the latest sample counts; [tested] includes timeouts,
 * [reachable] = ms ≥ 0, [underThreshold] = 0 ≤ ms < [thresholdMs].
 */
@Serializable
data class NodeFunnel(
    val sourceCount: Int,
    val poolSize: Long,
    val tested: Long,
    val reachable: Long,
    val underThreshold: Long,
    val thresholdMs: Int,
)

/** Contract §15.d: platform-local progress of a scene re-test scan ("正在检测 138/512"); not part of the FFI. */
data class ScanProgress(val done: Int, val total: Int) {
    val fraction: Float get() = if (total <= 0) 0f else (done.toFloat() / total).coerceIn(0f, 1f)
}

@Serializable
data class ServiceHealth(val appId: String, val name: String, val ok: Boolean, val checkedAt: Long)

@Serializable
data class ExitChange(
    val sceneId: String?,
    val fromRegion: String,
    val fromIp: String?,
    val toRegion: String,
    val toIp: String?,
    val affectedApps: List<String> = emptyList(),
    val unchangedApps: List<String> = emptyList(),
)

// ── 4. Policy groups ────────────────────────────────────────────────────────

@Serializable
enum class GroupType {
    @SerialName("select") SELECT,
    @SerialName("url_test") URL_TEST,
    @SerialName("fallback") FALLBACK,
    @SerialName("load_balance") LOAD_BALANCE,
    @SerialName("relay") RELAY,
}

@Serializable
data class PolicyGroup(
    val name: String,
    val type: GroupType,
    val selected: String?,
    val memberCount: Int,
    val testedAt: Long? = null,
)

// ── 5. Node library ─────────────────────────────────────────────────────────

@Serializable
data class NodeSummary(
    val id: NodeId,
    val name: String,
    val region: String,
    val city: String? = null,
    val carrier: String? = null,
    val tag: String? = null,
    val protocol: String,
    val multiplier: Float? = null,
    val latencyMs: Int? = null,
)

@Serializable
data class RegionSection(val region: String, val name: String, val count: Long, val rowOffset: Long)

@Serializable
/**
 * Contract §18.a (v0.6): [reachableCount] = `nodeFunnel(now, latencyFreshMillis, 200).reachable`, null when the funnel
 * could not be read (never substituted). [funnelTested] is the `tested` of that **same** call — the header sentence
 * 「可连通 {reachable} · 已检测 {tested}」 takes both numbers from one funnel so reachable ≤ tested always holds; it is
 * Android-local (not in the contract record) and null exactly when [reachableCount] is. [testedCount] keeps its
 * original meaning (scan progress etc.).
 */
data class NodeIndex(
    val total: Long,
    val sections: List<RegionSection>,
    val testedCount: Long,
    val reachableCount: Long? = null,
    val funnelTested: Long? = null,
)

@Serializable
data class NodeQueryResult(
    val query: String,
    val total: Long,
    val sections: List<RegionSection>,
    val highlights: List<String>,
    val tookMicros: Long,
    val token: Long,
) {
    /** Virtual list row count: every section contributes one header row. */
    val rowCount: Long get() = total + sections.size
}

@Serializable
data class NodePage(val rows: List<NodeSummary>, val offset: Long, val total: Long)

@Serializable
data class LatencyUpdate(val id: NodeId, val latencyMs: Int, val at: Long)

@Serializable
data class NodeDetail(
    val summary: NodeSummary,
    val server: String,
    val port: Int,
    val subscription: String,
    val extra: Map<String, String> = emptyMap(),
    val latencyMs: Int? = null,
    val latencyAt: Long? = null,
)

// ── 6. Rules ────────────────────────────────────────────────────────────────

@Serializable
enum class LayerKind {
    @SerialName("override") OVERRIDE,
    @SerialName("subscription") SUBSCRIPTION,
    @SerialName("domain") DOMAIN,
    @SerialName("ip") IP,
}

@Serializable
data class RuleLayer(
    val index: Int,
    val kind: LayerKind,
    val name: String,
    val count: Long,
    val note: String,
    val updatedAt: Long? = null,
)

@Serializable
data class RuleStats(val total: Long, val layers: List<RuleLayer>, val compiled: Boolean, val diskBytes: Long)

@Serializable
data class RuleTrace(
    val input: String,
    val isIp: Boolean,
    val layerIndex: Int?,
    val rule: String,
    val ruleNo: Long?,
    val policy: String,
    val scene: Scene? = null,
    val exitIp: String? = null,
    val tookMicros: Long,
)

// ── 7. Subscriptions ────────────────────────────────────────────────────────

@Serializable
data class SubscriptionDiff(
    val addedNodes: Long,
    val removedNodes: Long,
    val ruleChanges: Long,
    val overridesKept: Boolean,
    val scenesRetested: Boolean,
    /** Contract §29.b: the effective body (script result when §26 applies) changed; usage / expiry-only updates are false. */
    val contentChanged: Boolean = false,
    /** Contract §29.b: this is the active subscription (first in the list, §22.a). */
    val isActive: Boolean = false,
)

@Serializable
data class Subscription(
    val id: String,
    val name: String,
    val url: String? = null,
    val nodeCount: Long,
    val usedBytes: Long? = null,
    val totalBytes: Long? = null,
    val remainingBytes: Long? = null,
    val expiresAt: Long? = null,
    val updatedAt: Long? = null,
    val autoUpdateHours: Int = 12,
    val lastDiff: SubscriptionDiff? = null,
)

/** Contract §26.a `OverrideScriptErrorKind` (serialised names). */
@Serializable
enum class OverrideScriptErrorKind {
    @SerialName("syntax") SYNTAX,
    @SerialName("runtime") RUNTIME,
    @SerialName("timeout") TIMEOUT,
    @SerialName("memory") MEMORY,
    @SerialName("bad_return") BAD_RETURN,
    @SerialName("rejected") REJECTED,
    @SerialName("too_large") TOO_LARGE,
    @SerialName("invalid_output") INVALID_OUTPUT,
    @SerialName("unsupported") UNSUPPORTED;

    val wire: String get() = name.lowercase()

    companion object {
        /** `override_invalid: <kind>: <text>` (§26.b, possibly behind UniFFI's `v1=`) → its kind; null when absent. */
        fun fromMessage(message: String?): OverrideScriptErrorKind? {
            val m = message ?: return null
            val at = m.indexOf(PREFIX).takeIf { it >= 0 } ?: return null
            val kind = m.substring(at + PREFIX.length).trimStart().substringBefore(':').trim()
            return entries.firstOrNull { it.wire == kind }
        }
        const val PREFIX = "override_invalid:"
    }
}

/** Contract §26.a. `message` is the engine's text: logs / collapsed details only. */
@Serializable
data class OverrideScriptLog(val level: String, val message: String)

@Serializable
data class OverrideScriptRun(
    val ok: Boolean,
    val error: OverrideScriptErrorKind? = null,
    val message: String? = null,
    val logs: List<OverrideScriptLog> = emptyList(),
    val ignoredKeys: List<String> = emptyList(),
    val durationMs: Long = 0,
    val nodeCount: Long = 0,
    /** §26.a: node / rule changes (test run: against the sample; save: against the previous effective body). */
    val diff: SubscriptionDiff? = null,
)

@Serializable
data class SubscriptionsSummary(val count: Int, val totalNodes: Long)

@Serializable
enum class ImportSource {
    @SerialName("url") URL,
    @SerialName("clipboard") CLIPBOARD,
    @SerialName("qr") QR,
    @SerialName("file") FILE,
}

// ── 8. Connections, logs, settings ──────────────────────────────────────────

@Serializable
data class ConnectionInfo(
    val id: String,
    val host: String,
    val app: String? = null,
    val scene: String? = null,
    val node: String,
    val upBytes: Long,
    val downBytes: Long,
    val startedAt: Long,
)

@Serializable
enum class LogLevel {
    @SerialName("debug") DEBUG,
    @SerialName("info") INFO,
    @SerialName("warning") WARNING,
    @SerialName("error") ERROR,
}

@Serializable
data class LogLine(val at: Long, val level: LogLevel, val message: String)

@Serializable
enum class Accent {
    @SerialName("blue") BLUE,
    @SerialName("green") GREEN,
    @SerialName("orange") ORANGE,
    @SerialName("pink") PINK,
}

@Serializable
enum class Appearance {
    @SerialName("system") SYSTEM,
    @SerialName("dark") DARK,
    @SerialName("light") LIGHT,
}

@Serializable
data class DnsSettings(
    val fakeIp: Boolean = true,
    val nameservers: List<String> = listOf("https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"),
    val fallback: List<String> = emptyList(),
    val ipv6: Boolean = false,
)

/** contract §13. */
@Serializable
enum class TunStack { @SerialName("system") SYSTEM, @SerialName("gvisor") GVISOR, @SerialName("mixed") MIXED }

@Serializable
data class TunSettings(
    val stack: TunStack = TunStack.GVISOR,
    val mtu: Int = 9000,
    val ipv6: Boolean = false,
    val strictRoute: Boolean = true,
    /** Android-only extension (per-app VPN exclusion); not in the shared contract. */
    val excludedApps: List<String> = emptyList(),
)

@Serializable
data class Settings(
    /** Contract §16.c defaults (prototype settings page): on-demand on, trusted Wi‑Fi disconnects, no change review. */
    val onDemand: Boolean = true,
    /** First-install default is empty (audit #208 U7); the prototype's "家" lives only in the demo engine. */
    val trustedWifi: List<String> = emptyList(),
    val disconnectOnTrusted: Boolean = true,
    val localProxyPort: Int = 7890,
    val localProxyAuth: Boolean = true,
    val localProxyEnabled: Boolean = false,
    val testOnWifiOnly: Boolean = true,
    val latencyTtlHours: Int = 24,
    val autoUpdateHours: Int = 12,
    val updateOnWifiOnly: Boolean = true,
    val showChangesBeforeUpdate: Boolean = false,
    val dns: DnsSettings = DnsSettings(),
    val tun: TunSettings = TunSettings(),
    val accent: Accent = Accent.BLUE,
    val appearance: Appearance = Appearance.SYSTEM,
    /** Deprecated (§16.c U19): kept only so older blobs decode; never shown, never read. */
    val shareAnonymousPattern: Boolean = false,
    /** §16.c: only adds a diagnostics summary to the log export; read nowhere else. */
    val shareDiagnostics: Boolean = false,
    /**
     * Contract §27.a: the selected kernel, kept as chosen. A kernel this build does not have runs as mihomo
     * ([Kernels.effective]) without overwriting this value. Changing it takes effect on reconnect.
     */
    val kernel: KernelKind = KernelKind.MIHOMO,
    /** Contract §28.d: STUN (UDP 3478 / 19302) goes through a proxy in rule mode. Off by default; hot-reloads. */
    val webrtcLeakProtection: Boolean = false,
)

/**
 * Contract §27.a `KernelKind`: serialized `mihomo` / `singbox`; the desktop spelling `sing-box` reads as singbox.
 * Any other value fails this field only (SettingsCodec falls back to mihomo).
 */
@Serializable(with = KernelKindSerializer::class)
enum class KernelKind(val id: String) {
    MIHOMO("mihomo"),
    SINGBOX("singbox");

    companion object {
        fun parse(raw: String): KernelKind? = when (raw.trim().lowercase()) {
            "mihomo" -> MIHOMO
            "singbox", "sing-box" -> SINGBOX
            else -> null
        }
    }
}

object KernelKindSerializer : kotlinx.serialization.KSerializer<KernelKind> {
    override val descriptor = kotlinx.serialization.descriptors.PrimitiveSerialDescriptor("KernelKind", kotlinx.serialization.descriptors.PrimitiveKind.STRING)
    override fun serialize(encoder: kotlinx.serialization.encoding.Encoder, value: KernelKind) = encoder.encodeString(value.id)
    override fun deserialize(decoder: kotlinx.serialization.encoding.Decoder): KernelKind {
        val raw = decoder.decodeString()
        return KernelKind.parse(raw) ?: throw kotlinx.serialization.SerializationException("unknown kernel: $raw")
    }
}

@Serializable
data class StorageInfo(val nodesBytes: Long, val rulesBytes: Long, val freeBytes: Long)

// ── 9. Command search ───────────────────────────────────────────────────────

@Serializable
enum class CommandKind {
    @SerialName("switch_node") SWITCH_NODE,
    @SerialName("switch_mode") SWITCH_MODE,
    @SerialName("open_node_query") OPEN_NODE_QUERY,
    @SerialName("test_rule") TEST_RULE,
    @SerialName("open_page") OPEN_PAGE,
    @SerialName("toggle_connection") TOGGLE_CONNECTION,
}

@Serializable
data class CommandSuggestion(
    val kind: CommandKind,
    val title: String,
    val subtitle: String? = null,
    val payload: String,
)


// ── 13. v0.1: connection trace (prototype trace sheet) ─────────────────────────
@Serializable
enum class TraceTarget { @SerialName("unchanged") UNCHANGED, @SerialName("direct") DIRECT, @SerialName("scene") SCENE }

@Serializable
data class TraceOverride(val target: TraceTarget, val sceneId: String? = null, val persistent: Boolean)

@Serializable
data class ConnectionTrace(
    val host: String,
    val lastSeenAt: Long,
    val connections: Int,
    val totalBytes: Long,
    val rule: String,
    val ruleSource: String? = null,
    val scene: String? = null,
    val sceneSource: String? = null,
    val node: NodeSummary? = null,
    val via: String? = null,
    val exitIp: String? = null,
    val exitRegion: String? = null,
    val exitStableDays: Int? = null,
    val override: TraceOverride? = null,
)
