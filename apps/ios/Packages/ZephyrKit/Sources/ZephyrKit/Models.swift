// 领域模型 —— 与 contract/zephyr-engine.md v0 逐项一致。
// 全部是值类型：public、Sendable、Hashable、Codable（App Group 共享给小组件 / 实时活动）。
// 字段名照抄契约（lowerCamelCase）；序列化名用契约的 snake_case（CodingKeys）。
// 时间 = 毫秒 Unix 时间戳 Int64；速率 = 字节/秒 Int64；流量 = 字节 Int64；延迟 = 毫秒 Int32（nil 未测，-1 超时）。

import Foundation

/// 节点 ID。核心：server+port+protocol 指纹；Mock：`region * 100_000_000 + index`。同一订阅内跨更新稳定。
public typealias NodeId = UInt64

// MARK: - §10 错误

public enum ErrorCode: String, Sendable, Hashable, Codable, CaseIterable {
    case notRunning = "not_running"
    case vpnPermissionDenied = "vpn_permission_denied"
    case networkUnavailable = "network_unavailable"
    case subscriptionInvalid = "subscription_invalid"
    /// 契约 v0.1 / §16 ②（E07）：还没有订阅（不是订阅坏了）。连接失败时不退避、暂停按需，提示先添加订阅（#1 C 22:01 ③）。
    case subscriptionNotFound = "subscription_not_found"
    case subscriptionFetchFailed = "subscription_fetch_failed"
    case nodeNotFound = "node_not_found"
    case sceneNotFound = "scene_not_found"
    case groupNotFound = "group_not_found"
    case ruleInputInvalid = "rule_input_invalid"
    case coreCrashed = "core_crashed"
    case storageFull = "storage_full"
    /// 契约 v0.13 §26.e：覆写脚本语法 / 沙箱 / 运行失败（文案按 `OverrideScriptErrorKind` 细分，message 只进日志）。
    case overrideInvalid = "override_invalid"
    /// 契约 v0.14 §27.f：所选内核不在本构建 / 本平台，或渲染器未随子模块带来。
    case kernelUnavailable = "kernel_unavailable"
    /// 契约 v0.14 §27.f：订阅的节点 / 规则无法在所选内核上保真运行（§27.e ②，不自动回落 mihomo）。
    case kernelUnsupported = "kernel_unsupported"
    case cancelled
    case `internal`
}

/// 引擎统一错误。文案不由引擎给，UI 按 `code` 本地化；`message` 只用于日志。
public struct ZephyrError: Error, Sendable, Hashable, Codable, CustomStringConvertible {
    public var code: ErrorCode
    public var message: String
    public init(code: ErrorCode, message: String = "") { self.code = code; self.message = message }
    public var description: String { "ZephyrError(\(code.rawValue)): \(message)" }
}

// MARK: - §1 连接与模式

public enum ConnectionStatus: String, Sendable, Hashable, Codable, CaseIterable {
    case disconnected, connecting, connected, disconnecting, failed
}

public enum ProxyMode: String, Sendable, Hashable, Codable, CaseIterable {
    case rule, global, direct
}

public enum NetworkKind: String, Sendable, Hashable, Codable, CaseIterable {
    case wifi, cellular, ethernet, other
}

public struct NetworkInfo: Sendable, Hashable, Codable {
    public var kind: NetworkKind
    public var name: String?
    public var trusted: Bool
    public init(kind: NetworkKind, name: String? = nil, trusted: Bool = false) {
        self.kind = kind; self.name = name; self.trusted = trusted
    }
}

public struct ConnectionState: Sendable, Hashable, Codable {
    public var status: ConnectionStatus
    public var mode: ProxyMode
    /// 进入 connected 的时间（ms）。
    public var since: Int64?
    /// mode == global 时的出口。
    public var globalNodeId: NodeId?
    public var network: NetworkInfo?
    /// status == failed 时。
    public var error: ZephyrError?

    public init(status: ConnectionStatus, mode: ProxyMode, since: Int64? = nil, globalNodeId: NodeId? = nil,
                network: NetworkInfo? = nil, error: ZephyrError? = nil) {
        self.status = status; self.mode = mode; self.since = since
        self.globalNodeId = globalNodeId; self.network = network; self.error = error
    }

    enum CodingKeys: String, CodingKey {
        case status, mode, since, network, error
        case globalNodeId = "global_node_id"
    }
}

// MARK: - §2 流量与用量

public struct TrafficSample: Sendable, Hashable, Codable {
    public var at: Int64
    public var upBps: Int64
    public var downBps: Int64
    public init(at: Int64, upBps: Int64, downBps: Int64) { self.at = at; self.upBps = upBps; self.downBps = downBps }
    enum CodingKeys: String, CodingKey { case at; case upBps = "up_bps"; case downBps = "down_bps" }
}

public struct UsageSummary: Sendable, Hashable, Codable {
    public var todayBytes: Int64
    /// "4 个地区"
    public var regionsToday: Int32
    /// "6 小时在线"
    public var onlineMillisToday: Int64
    /// "38 ms 最快"
    public var fastestLatencyMs: Int32?
    /// 24 个，今日每小时字节。
    public var hourly: [Int64]
    public init(todayBytes: Int64, regionsToday: Int32, onlineMillisToday: Int64, fastestLatencyMs: Int32?, hourly: [Int64]) {
        self.todayBytes = todayBytes; self.regionsToday = regionsToday; self.onlineMillisToday = onlineMillisToday
        self.fastestLatencyMs = fastestLatencyMs; self.hourly = hourly
    }
    enum CodingKeys: String, CodingKey {
        case todayBytes = "today_bytes", regionsToday = "regions_today", onlineMillisToday = "online_millis_today"
        case fastestLatencyMs = "fastest_latency_ms", hourly
    }
}

// MARK: - §3 场景

public enum SceneKind: String, Sendable, Hashable, Codable, CaseIterable {
    case ai, video, other, custom
}

public enum SceneSource: String, Sendable, Hashable, Codable, CaseIterable {
    case auto, manual
    case subscriptionGroup = "subscription_group"
}

/// 契约 §14.z：场景内单个服务的健康（"Claude 不可用 / GPT、Gemini 正常"）。
public struct ServiceHealth: Sendable, Hashable, Codable {
    public var appId: String
    public var name: String
    public var ok: Bool
    public var checkedAt: Int64
    public init(appId: String, name: String, ok: Bool, checkedAt: Int64) {
        self.appId = appId; self.name = name; self.ok = ok; self.checkedAt = checkedAt
    }
    enum CodingKeys: String, CodingKey { case name, ok; case appId = "app_id", checkedAt = "checked_at" }
}

/// 契约 v0.2「场景自动切换」+ §14.y：一轮出口探测里某场景的已选节点无响应。
/// `switchedTo == nil`：未自动切换（AI 场景，出口 IP 只能由用户确认后更改），只提示；
/// 否则核心已在热备内切换并已在 mihomo 里选中，`previousNodeId` 用于撤销。
public struct SceneFailoverNotice: Sendable, Hashable {
    public var sceneId: String
    public var sceneName: String
    public var failedNode: String
    public var switchedTo: String?
    public var previousNodeId: NodeId?
    public init(sceneId: String, sceneName: String, failedNode: String, switchedTo: String? = nil, previousNodeId: NodeId? = nil) {
        self.sceneId = sceneId; self.sceneName = sceneName; self.failedNode = failedNode
        self.switchedTo = switchedTo; self.previousNodeId = previousNodeId
    }
}

/// 契约 §13 overrideHost 的目标；unchanged = 清除覆写。
public enum TraceTarget: String, Sendable, Hashable, Codable, CaseIterable {
    case unchanged, direct, scene
}

public struct SceneException: Sendable, Hashable, Codable {
    /// 显示名（核心按应用目录给出，如 "ChatGPT"）。
    public var app: String
    public var node: NodeSummary
    /// 应用目录 id（契约 §10 场景：chatgpt / claude / gemini …），`setSceneException` 用。
    /// 不参与编码（fixture 无此字段）；未知时为 nil，按显示名匹配。
    public var appId: String?
    public init(app: String, node: NodeSummary, appId: String? = nil) { self.app = app; self.node = node; self.appId = appId }
    enum CodingKeys: String, CodingKey { case app, node }
}

public struct Scene: Sendable, Hashable, Codable, Identifiable {
    /// "ai" | "video" | "other" | 自定义 uuid
    public var id: String
    public var kind: SceneKind
    public var name: String
    public var available: Int32
    public var selected: NodeSummary
    public var exitIp: String?
    public var source: SceneSource
    public var testedAt: Int64?
    public var note: String?
    public var exceptions: [SceneException]
    /// 未探测过的服务不出现；空 = 不显示服务行（契约 §14.z）。不参与编码（fixture 无此字段）。
    public var services: [ServiceHealth] = []
    /// 契约 §15.e：场景重测用的查询（当前节点所在地区；未选节点为空串 = 全库），传给 `scanLatency(query:)`。
    /// 不参与编码（fixture 无此字段）；未给时取所选节点地区，与核心语义一致。
    public var scanQuery: String = ""
    /// 契约 §15.h：场景节点过滤；nil = 不过滤。不参与编码（fixture 无此字段）。
    public var nodeFilter: SceneNodeFilter? = nil

    /// 界面显示名：内置场景（AI / 视频 / 其他）的名称是核心给的中文原文，按目录键本地化；
    /// 用户自定义场景原样显示（D-P2-12）。
    public var displayName: String { Scene.displayName(name, kind: kind) }

    public static func displayName(_ name: String, kind: SceneKind) -> String {
        kind == .custom ? name : ZL.tr(name)
    }

    public init(id: String, kind: SceneKind, name: String, available: Int32, selected: NodeSummary, exitIp: String? = nil,
                source: SceneSource, testedAt: Int64? = nil, note: String? = nil, exceptions: [SceneException] = [],
                services: [ServiceHealth] = [], scanQuery: String? = nil, nodeFilter: SceneNodeFilter? = nil) {
        self.id = id; self.kind = kind; self.name = name; self.available = available; self.selected = selected
        self.exitIp = exitIp; self.source = source; self.testedAt = testedAt; self.note = note; self.exceptions = exceptions
        self.services = services
        self.scanQuery = scanQuery ?? selected.region
        self.nodeFilter = nodeFilter
    }
    enum CodingKeys: String, CodingKey {
        case id, kind, name, available, selected, source, note, exceptions
        case exitIp = "exit_ip", testedAt = "tested_at"
    }
}

/// 契约 §15.h：场景节点过滤（允许值只此一个；nil = 不过滤）。
public enum SceneNodeFilter: String, Sendable, Hashable, Codable, CaseIterable {
    case uhd
}

/// 契约 §15.h previewSceneNodeFilter 的结果（“22 个中 14 个支持 4K，当前节点保持不变”）。
public struct NodeFilterPreview: Sendable, Hashable {
    /// 候选中满足过滤的个数。
    public var matching: Int
    /// 不加过滤时的候选个数（与 Scene.available 同口径）。
    public var total: Int
    /// 当前地区节点库中满足过滤的个数（不看测速）；0 = 根本没有 4K 节点，平台禁用指令。
    public var poolMatching: Int64
    /// 当前节点满足过滤，或场景尚未选节点。
    public var currentKept: Bool
    /// currentKept = false 时：满足过滤的最快候选；没有已测候选时为 nil。
    public var suggested: NodeSummary?
    /// = previewSceneChange(sceneId, suggested.id)。
    public var change: ExitChange?
    public init(matching: Int, total: Int, poolMatching: Int64, currentKept: Bool, suggested: NodeSummary? = nil, change: ExitChange? = nil) {
        self.matching = matching; self.total = total; self.poolMatching = poolMatching; self.currentKept = currentKept
        self.suggested = suggested; self.change = change
    }
}

/// "更改出口 IP？"确认弹层。
public struct ExitChange: Sendable, Hashable, Codable {
    /// nil = 全局
    public var sceneId: String?
    public var fromRegion: String
    public var fromIp: String?
    public var toRegion: String
    public var toIp: String?
    public var affectedApps: [String]
    public var unchangedApps: [String]
    public init(sceneId: String?, fromRegion: String, fromIp: String?, toRegion: String, toIp: String?,
                affectedApps: [String] = [], unchangedApps: [String] = []) {
        self.sceneId = sceneId; self.fromRegion = fromRegion; self.fromIp = fromIp; self.toRegion = toRegion
        self.toIp = toIp; self.affectedApps = affectedApps; self.unchangedApps = unchangedApps
    }
    enum CodingKeys: String, CodingKey {
        case sceneId = "scene_id", fromRegion = "from_region", fromIp = "from_ip", toRegion = "to_region"
        case toIp = "to_ip", affectedApps = "affected_apps", unchangedApps = "unchanged_apps"
    }
}

// MARK: - §4 策略组

public enum GroupType: String, Sendable, Hashable, Codable, CaseIterable {
    case select
    case urlTest = "url_test"
    case fallback
    case loadBalance = "load_balance"
    case relay
}

public struct PolicyGroup: Sendable, Hashable, Codable, Identifiable {
    public var name: String
    public var type: GroupType
    public var selected: String?
    public var memberCount: Int32
    public var testedAt: Int64?
    public var id: String { name }
    public init(name: String, type: GroupType, selected: String? = nil, memberCount: Int32, testedAt: Int64? = nil) {
        self.name = name; self.type = type; self.selected = selected; self.memberCount = memberCount; self.testedAt = testedAt
    }
    enum CodingKeys: String, CodingKey {
        case name, type, selected
        case memberCount = "member_count", testedAt = "tested_at"
    }
}

// MARK: - §5 节点库

public struct NodeSummary: Sendable, Hashable, Codable, Identifiable {
    public var id: NodeId
    /// "东京 NTT IPLC 03 ×1.5"
    public var name: String
    /// ISO 3166 alpha-2，"JP"
    public var region: String
    public var city: String?
    public var carrier: String?
    /// IPLC|IEPL|BGP|家宽|原生
    public var tag: String?
    /// VLESS|Hy2|TUIC|SS|Trojan
    public var `protocol`: String
    public var multiplier: Float?
    /// 只给缓存值。nil = 未测/过期，-1 = 超时。
    public var latencyMs: Int32?
    /// 契约 §15.h：支持 4K（名字含 4K / UHD / 8K）。不参与编码（fixture 无此字段）。
    public var uhd: Bool = false

    public init(id: NodeId, name: String, region: String, city: String? = nil, carrier: String? = nil, tag: String? = nil,
                protocol: String, multiplier: Float? = nil, latencyMs: Int32? = nil, uhd: Bool = false) {
        self.id = id; self.name = name; self.region = region; self.city = city; self.carrier = carrier
        self.tag = tag; self.protocol = `protocol`; self.multiplier = multiplier; self.latencyMs = latencyMs
        self.uhd = uhd
    }
    enum CodingKeys: String, CodingKey {
        case id, name, region, city, carrier, tag, `protocol`, multiplier
        case latencyMs = "latency_ms"
    }
}

/// `rowOffset` 是该分区头行在虚拟列表里的行号（含之前所有分区头）。
public struct RegionSection: Sendable, Hashable, Codable, Identifiable {
    public var region: String
    public var name: String
    public var count: Int64
    public var rowOffset: Int64
    public var id: String { region }
    public init(region: String, name: String, count: Int64, rowOffset: Int64) {
        self.region = region; self.name = name; self.count = count; self.rowOffset = rowOffset
    }
    enum CodingKeys: String, CodingKey { case region, name, count; case rowOffset = "row_offset" }
}

public struct NodeIndex: Sendable, Hashable, Codable {
    public var total: Int64
    public var sections: [RegionSection]
    public var testedCount: Int64
    /// 契约 §18.a（v0.6 追加，可选）：`nodeFunnel(now, latencyFreshMillis, 200).reachable`；取不到为 nil，不代填。
    public var reachableCount: Int64?
    /// 与 `reachableCount` **同一次** `nodeFunnel` 的 `tested`（iOS 本地字段，不在契约 record 里）。
    /// 节点页判断句「可连通 x · 已检测 N」两个数都取这一次调用，保证 reachable ≤ tested；与 `reachableCount` 同为 nil。
    /// `testedCount` 原定义不变（扫描进度、页脚等照旧用它）。
    public var funnelTested: Int64?
    public init(total: Int64, sections: [RegionSection], testedCount: Int64,
                reachableCount: Int64? = nil, funnelTested: Int64? = nil) {
        self.total = total; self.sections = sections; self.testedCount = testedCount
        self.reachableCount = reachableCount; self.funnelTested = reachableCount == nil ? nil : funnelTested
    }
    enum CodingKeys: String, CodingKey {
        case total, sections; case testedCount = "tested_count"
        case reachableCount = "reachable_count"; case funnelTested = "funnel_tested"
    }
}

public struct NodeQueryResult: Sendable, Hashable, Codable {
    public var query: String
    public var total: Int64
    /// 只含命中的分区，rowOffset 按结果重排。
    public var sections: [RegionSection]
    public var highlights: [String]
    public var tookMicros: Int64
    /// 结果句柄，配合 nodeRows 分页。
    public var token: Int64
    public init(query: String, total: Int64, sections: [RegionSection], highlights: [String], tookMicros: Int64, token: Int64) {
        self.query = query; self.total = total; self.sections = sections; self.highlights = highlights
        self.tookMicros = tookMicros; self.token = token
    }
    enum CodingKeys: String, CodingKey {
        case query, total, sections, highlights, token
        case tookMicros = "took_micros"
    }
}

public struct NodePage: Sendable, Hashable, Codable {
    public var rows: [NodeSummary]
    public var offset: Int64
    public var total: Int64
    public init(rows: [NodeSummary], offset: Int64, total: Int64) { self.rows = rows; self.offset = offset; self.total = total }
}

/// 扫描进度（契约 §15.d，平台本地，不过 FFI）：首页“正在检测 done/total”与场景行进度条。
public struct ScanProgress: Sendable, Hashable {
    public var done: Int
    public var total: Int
    public init(done: Int, total: Int) { self.done = done; self.total = total }
    /// 0…1，total 为 0 时为 0。
    public var fraction: Double { total > 0 ? min(1, Double(done) / Double(total)) : 0 }
}

public struct LatencyUpdate: Sendable, Hashable, Codable {
    public var id: NodeId
    public var latencyMs: Int32
    public var at: Int64
    public init(id: NodeId, latencyMs: Int32, at: Int64) { self.id = id; self.latencyMs = latencyMs; self.at = at }
    enum CodingKeys: String, CodingKey { case id, at; case latencyMs = "latency_ms" }
}

public struct NodeDetail: Sendable, Hashable, Codable {
    public var summary: NodeSummary
    /// 已脱敏
    public var server: String
    public var port: Int32
    public var subscription: String
    public var extra: [String: String]
    public init(summary: NodeSummary, server: String, port: Int32, subscription: String, extra: [String: String] = [:]) {
        self.summary = summary; self.server = server; self.port = port; self.subscription = subscription; self.extra = extra
    }
}

// MARK: - §6 规则

public enum LayerKind: String, Sendable, Hashable, Codable, CaseIterable {
    case override, subscription, domain, ip
}

public struct RuleLayer: Sendable, Hashable, Codable, Identifiable {
    public var index: Int32
    public var kind: LayerKind
    public var name: String
    public var count: Int64
    public var note: String
    public var updatedAt: Int64?
    public var id: Int32 { index }
    public init(index: Int32, kind: LayerKind, name: String, count: Int64, note: String, updatedAt: Int64? = nil) {
        self.index = index; self.kind = kind; self.name = name; self.count = count; self.note = note; self.updatedAt = updatedAt
    }
    enum CodingKeys: String, CodingKey { case index, kind, name, count, note; case updatedAt = "updated_at" }
}

public struct RuleStats: Sendable, Hashable, Codable {
    public var total: Int64
    public var layers: [RuleLayer]
    public var compiled: Bool
    public var diskBytes: Int64
    public init(total: Int64, layers: [RuleLayer], compiled: Bool, diskBytes: Int64) {
        self.total = total; self.layers = layers; self.compiled = compiled; self.diskBytes = diskBytes
    }
    enum CodingKeys: String, CodingKey { case total, layers, compiled; case diskBytes = "disk_bytes" }
}

public struct RuleTrace: Sendable, Hashable, Codable {
    public var input: String
    public var isIp: Bool
    /// nil = 落到 MATCH（第 layers.count+1 层"其余流量"）
    public var layerIndex: Int32?
    /// "DOMAIN-SUFFIX,github.com" | "MATCH"
    public var rule: String
    /// 该层内序号，"#41"
    public var ruleNo: Int64?
    /// "DIRECT" | "REJECT" | 场景 id
    public var policy: String
    public var scene: Scene?
    public var exitIp: String?
    public var tookMicros: Int64
    public init(input: String, isIp: Bool, layerIndex: Int32?, rule: String, ruleNo: Int64?, policy: String,
                scene: Scene? = nil, exitIp: String? = nil, tookMicros: Int64) {
        self.input = input; self.isIp = isIp; self.layerIndex = layerIndex; self.rule = rule; self.ruleNo = ruleNo
        self.policy = policy; self.scene = scene; self.exitIp = exitIp; self.tookMicros = tookMicros
    }
    enum CodingKeys: String, CodingKey {
        case input, rule, policy, scene
        case isIp = "is_ip", layerIndex = "layer_index", ruleNo = "rule_no", exitIp = "exit_ip", tookMicros = "took_micros"
    }
}

// MARK: - §7 订阅与配置

public struct SubscriptionDiff: Sendable, Hashable, Codable {
    public var addedNodes: Int64
    public var removedNodes: Int64
    public var ruleChanges: Int64
    public var overridesKept: Bool
    public var scenesRetested: Bool
    public init(addedNodes: Int64, removedNodes: Int64, ruleChanges: Int64, overridesKept: Bool, scenesRetested: Bool) {
        self.addedNodes = addedNodes; self.removedNodes = removedNodes; self.ruleChanges = ruleChanges
        self.overridesKept = overridesKept; self.scenesRetested = scenesRetested
    }
    enum CodingKeys: String, CodingKey {
        case addedNodes = "added_nodes", removedNodes = "removed_nodes", ruleChanges = "rule_changes"
        case overridesKept = "overrides_kept", scenesRetested = "scenes_retested"
    }
}

public struct Subscription: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    /// 已脱敏
    public var url: String?
    public var nodeCount: Int64
    public var usedBytes: Int64?
    public var totalBytes: Int64?
    public var remainingBytes: Int64?
    public var expiresAt: Int64?
    public var updatedAt: Int64?
    public var autoUpdateHours: Int32
    public var lastDiff: SubscriptionDiff?
    public init(id: String, name: String, url: String? = nil, nodeCount: Int64, usedBytes: Int64? = nil, totalBytes: Int64? = nil,
                remainingBytes: Int64? = nil, expiresAt: Int64? = nil, updatedAt: Int64? = nil, autoUpdateHours: Int32,
                lastDiff: SubscriptionDiff? = nil) {
        self.id = id; self.name = name; self.url = url; self.nodeCount = nodeCount; self.usedBytes = usedBytes
        self.totalBytes = totalBytes; self.remainingBytes = remainingBytes; self.expiresAt = expiresAt
        self.updatedAt = updatedAt; self.autoUpdateHours = autoUpdateHours; self.lastDiff = lastDiff
    }
    enum CodingKeys: String, CodingKey {
        case id, name, url
        case nodeCount = "node_count", usedBytes = "used_bytes", totalBytes = "total_bytes"
        case remainingBytes = "remaining_bytes", expiresAt = "expires_at", updatedAt = "updated_at"
        case autoUpdateHours = "auto_update_hours", lastDiff = "last_diff"
    }
}

/// 契约 §7 `subscriptionsSummary()` 的返回 `{ count, totalNodes }`。
public struct SubscriptionsSummary: Sendable, Hashable, Codable {
    public var count: Int32
    public var totalNodes: Int64
    public init(count: Int32, totalNodes: Int64) { self.count = count; self.totalNodes = totalNodes }
    enum CodingKeys: String, CodingKey { case count; case totalNodes = "total_nodes" }
}

public enum ImportSource: String, Sendable, Hashable, Codable, CaseIterable {
    case url, clipboard, qr, file
}

// MARK: - §8 连接、日志、设置

public struct ConnectionInfo: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var host: String
    public var app: String?
    public var scene: String?
    public var node: String
    public var upBytes: Int64
    public var downBytes: Int64
    public var startedAt: Int64
    public init(id: String, host: String, app: String? = nil, scene: String? = nil, node: String,
                upBytes: Int64, downBytes: Int64, startedAt: Int64) {
        self.id = id; self.host = host; self.app = app; self.scene = scene; self.node = node
        self.upBytes = upBytes; self.downBytes = downBytes; self.startedAt = startedAt
    }
    enum CodingKeys: String, CodingKey {
        case id, host, app, scene, node
        case upBytes = "up_bytes", downBytes = "down_bytes", startedAt = "started_at"
    }
}

public enum LogLevel: String, Sendable, Hashable, Codable, CaseIterable, Comparable {
    case debug, info, warning, error
    var rank: Int { switch self { case .debug: 0; case .info: 1; case .warning: 2; case .error: 3 } }
    public static func < (a: LogLevel, b: LogLevel) -> Bool { a.rank < b.rank }
}

public struct LogLine: Sendable, Hashable, Codable {
    public var at: Int64
    public var level: LogLevel
    public var message: String
    public init(at: Int64, level: LogLevel, message: String) { self.at = at; self.level = level; self.message = message }
}

public enum Accent: String, Sendable, Hashable, Codable, CaseIterable {
    case blue, green, orange, pink
}

public enum Appearance: String, Sendable, Hashable, Codable, CaseIterable {
    case system, dark, light
}

/// 契约 v0 未展开 DnsSettings 的字段；此处为 K 的最小定义（只追加，不改名）。
public struct DnsSettings: Sendable, Hashable, Codable {
    /// mihomo enhanced-mode：fake-ip
    public var fakeIp: Bool
    public var nameservers: [String]
    public var fallback: [String]
    public var ipv6: Bool
    /// 契约 §13 默认值：主 alidns → doh.pub；契约 v0.11 §23.a 起 fallback 默认为空（与 Android `Model.kt` 一致）。
    /// 已存设置恰好等于旧默认 `["https://1.1.1.1/dns-query"]` 时由核心按空处理，平台侧不迁移。
    public static let defaultNameservers = ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"]
    public static let defaultFallback: [String] = []
    /// #207 E09 之前 iOS 的出厂值（顺序反了、fallback 多了 dns.google）。设置页不能改 DNS，落盘值与之完全相同即视为“未改过”。
    static let legacyNameservers = ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query"]
    static let legacyFallback = ["https://1.1.1.1/dns-query", "https://dns.google/dns-query"]

    public init(fakeIp: Bool = true, nameservers: [String] = DnsSettings.defaultNameservers,
                fallback: [String] = DnsSettings.defaultFallback, ipv6: Bool = false) {
        self.fakeIp = fakeIp; self.nameservers = nameservers; self.fallback = fallback; self.ipv6 = ipv6
    }
    enum CodingKeys: String, CodingKey { case nameservers, fallback, ipv6; case fakeIp = "fake_ip" }
}

public enum TunStack: String, Sendable, Hashable, Codable, CaseIterable {
    case system, gvisor, mixed
}

/// 契约 v0 未展开 TunSettings 的字段；此处为 K 的最小定义。
public struct TunSettings: Sendable, Hashable, Codable {
    public var stack: TunStack
    public var mtu: Int32
    public var ipv6: Bool
    public var strictRoute: Bool
    /// 契约 §13：“iOS NE 默认 gvisor”（#207 E09/U8；此前为 .system）。
    public static let defaultStack: TunStack = .gvisor

    public init(stack: TunStack = TunSettings.defaultStack, mtu: Int32 = 9000, ipv6: Bool = false, strictRoute: Bool = true) {
        self.stack = stack; self.mtu = mtu; self.ipv6 = ipv6; self.strictRoute = strictRoute
    }
    enum CodingKeys: String, CodingKey { case stack, mtu, ipv6; case strictRoute = "strict_route" }
}

/// 契约 v0.14 §27.a：内核。序列化名 `mihomo` / `singbox`；读入时把桌面写法 `sing-box` 视为 singbox，不认识的值按 mihomo。
public enum KernelKind: String, Sendable, Hashable, Codable, CaseIterable {
    case mihomo, singbox

    public init(from decoder: Decoder) throws {
        let raw = (try? decoder.singleValueContainer().decode(String.self)) ?? ""
        self = KernelKind.parse(raw)
    }

    public static func parse(_ raw: String) -> KernelKind {
        switch raw.lowercased() {
        case "singbox", "sing-box": .singbox
        default: .mihomo
        }
    }

    /// 界面上的名字（事实性指称，copy-3.0：选项名写 `sing-box`）。
    public var displayName: String { self == .singbox ? "sing-box" : "mihomo" }
}

public struct Settings: Sendable, Hashable, Codable {
    public var onDemand: Bool
    public var trustedWifi: [String]
    public var disconnectOnTrusted: Bool
    public var localProxyPort: Int32
    public var localProxyAuth: Bool
    public var testOnWifiOnly: Bool
    public var latencyTtlHours: Int32
    public var autoUpdateHours: Int32
    public var updateOnWifiOnly: Bool
    public var showChangesBeforeUpdate: Bool
    public var dns: DnsSettings
    public var tun: TunSettings
    public var accent: Accent
    public var appearance: Appearance
    /// "图案由今天的流量生成，不含节点名称与 IP"
    public var shareAnonymousPattern: Bool
    /// 本地代理开关（契约 §14.z）；开时监听 127.0.0.1:localProxyPort。旧数据无此键 → false。
    public var localProxyEnabled: Bool = false
    /// 契约 v0.15 §28：WebRTC 防泄漏（规则模式下 STUN UDP 3478 / 19302 走代理）。旧数据无此键 → false。隧道运行中热重载。
    public var webrtcLeakProtection: Bool = false
    /// 契约 v0.14 §27.a：所选内核，默认 mihomo；改动后需重连（不热切换）。本构建没有所选内核时按 mihomo 运行、保留原值。
    public var kernel: KernelKind = .mihomo

    public init(onDemand: Bool, trustedWifi: [String], disconnectOnTrusted: Bool, localProxyPort: Int32, localProxyAuth: Bool,
                testOnWifiOnly: Bool, latencyTtlHours: Int32, autoUpdateHours: Int32, updateOnWifiOnly: Bool,
                showChangesBeforeUpdate: Bool, dns: DnsSettings, tun: TunSettings, accent: Accent, appearance: Appearance,
                shareAnonymousPattern: Bool, localProxyEnabled: Bool = false, webrtcLeakProtection: Bool = false,
                kernel: KernelKind = .mihomo) {
        self.onDemand = onDemand; self.trustedWifi = trustedWifi; self.disconnectOnTrusted = disconnectOnTrusted
        self.localProxyPort = localProxyPort; self.localProxyAuth = localProxyAuth; self.testOnWifiOnly = testOnWifiOnly
        self.latencyTtlHours = latencyTtlHours; self.autoUpdateHours = autoUpdateHours; self.updateOnWifiOnly = updateOnWifiOnly
        self.showChangesBeforeUpdate = showChangesBeforeUpdate; self.dns = dns; self.tun = tun; self.accent = accent
        self.appearance = appearance; self.shareAnonymousPattern = shareAnonymousPattern
        self.localProxyEnabled = localProxyEnabled
        self.webrtcLeakProtection = webrtcLeakProtection
        self.kernel = kernel
    }
    enum CodingKeys: String, CodingKey {
        case dns, tun, accent, appearance
        case onDemand = "on_demand", trustedWifi = "trusted_wifi", disconnectOnTrusted = "disconnect_on_trusted"
        case localProxyPort = "local_proxy_port", localProxyAuth = "local_proxy_auth", testOnWifiOnly = "test_on_wifi_only"
        case latencyTtlHours = "latency_ttl_hours", autoUpdateHours = "auto_update_hours", updateOnWifiOnly = "update_on_wifi_only"
        case showChangesBeforeUpdate = "show_changes_before_update", shareAnonymousPattern = "share_anonymous_pattern"
        case localProxyEnabled = "local_proxy_enabled"
        case webrtcLeakProtection = "webrtc_leak_protection"
        case kernel
    }
}

extension Settings {
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(onDemand: try c.decode(Bool.self, forKey: .onDemand), trustedWifi: try c.decode([String].self, forKey: .trustedWifi),
                  disconnectOnTrusted: try c.decode(Bool.self, forKey: .disconnectOnTrusted),
                  localProxyPort: try c.decode(Int32.self, forKey: .localProxyPort), localProxyAuth: try c.decode(Bool.self, forKey: .localProxyAuth),
                  testOnWifiOnly: try c.decode(Bool.self, forKey: .testOnWifiOnly), latencyTtlHours: try c.decode(Int32.self, forKey: .latencyTtlHours),
                  autoUpdateHours: try c.decode(Int32.self, forKey: .autoUpdateHours), updateOnWifiOnly: try c.decode(Bool.self, forKey: .updateOnWifiOnly),
                  showChangesBeforeUpdate: try c.decode(Bool.self, forKey: .showChangesBeforeUpdate),
                  dns: try c.decode(DnsSettings.self, forKey: .dns), tun: try c.decode(TunSettings.self, forKey: .tun),
                  accent: try c.decode(Accent.self, forKey: .accent), appearance: try c.decode(Appearance.self, forKey: .appearance),
                  shareAnonymousPattern: try c.decode(Bool.self, forKey: .shareAnonymousPattern),
                  localProxyEnabled: try c.decodeIfPresent(Bool.self, forKey: .localProxyEnabled) ?? false,
                  webrtcLeakProtection: (try? c.decodeIfPresent(Bool.self, forKey: .webrtcLeakProtection)) ?? false,
                  kernel: (try? c.decodeIfPresent(KernelKind.self, forKey: .kernel)) ?? .mihomo)
        migrateLegacyTunnelDefaults()
    }

    /// #207 E09：旧版本落盘的 settings.json 仍是旧出厂值（system 栈、旧 DNS 列表）时换成契约 §13 的默认值。
    /// 设置页没有 DNS / 栈的入口，DNS 两个列表都与旧出厂值逐字相同才视为用户没改过；否则一律保留。
    mutating func migrateLegacyTunnelDefaults() {
        guard dns.nameservers == DnsSettings.legacyNameservers, dns.fallback == DnsSettings.legacyFallback else { return }
        dns.nameservers = DnsSettings.defaultNameservers
        dns.fallback = DnsSettings.defaultFallback
        if tun.stack == .system { tun.stack = TunSettings.defaultStack }
    }
}

/// 契约 §15.c `nodeFunnel`：场景 sheet 的 lede 与漏斗计数。每个节点只看最近一次样本；
/// `tested` 含超时；`reachable` = ms ≥ 0；`underThreshold` = 0 ≤ ms < thresholdMs。
public struct NodeFunnel: Sendable, Hashable, Codable {
    public var sourceCount: Int
    public var poolSize: Int
    public var tested: Int
    public var reachable: Int
    public var underThreshold: Int
    public var thresholdMs: Int
    public init(sourceCount: Int, poolSize: Int, tested: Int, reachable: Int, underThreshold: Int, thresholdMs: Int) {
        self.sourceCount = sourceCount; self.poolSize = poolSize; self.tested = tested
        self.reachable = reachable; self.underThreshold = underThreshold; self.thresholdMs = thresholdMs
    }
}

/// 契约 §8 `storage()` 的返回 `{ nodesBytes, rulesBytes, freeBytes }`。
public struct StorageInfo: Sendable, Hashable, Codable {
    public var nodesBytes: Int64
    public var rulesBytes: Int64
    public var freeBytes: Int64
    public init(nodesBytes: Int64, rulesBytes: Int64, freeBytes: Int64) {
        self.nodesBytes = nodesBytes; self.rulesBytes = rulesBytes; self.freeBytes = freeBytes
    }
    enum CodingKeys: String, CodingKey { case nodesBytes = "nodes_bytes", rulesBytes = "rules_bytes", freeBytes = "free_bytes" }
}

// MARK: - §9 命令搜索

public enum CommandKind: String, Sendable, Hashable, Codable, CaseIterable {
    case switchNode = "switch_node"
    case switchMode = "switch_mode"
    case openNodeQuery = "open_node_query"
    case testRule = "test_rule"
    case openPage = "open_page"
    case toggleConnection = "toggle_connection"
}

public struct CommandSuggestion: Sendable, Hashable, Codable {
    public var kind: CommandKind
    public var title: String
    public var subtitle: String?
    public var payload: String
    public init(kind: CommandKind, title: String, subtitle: String? = nil, payload: String) {
        self.kind = kind; self.title = title; self.subtitle = subtitle; self.payload = payload
    }
}

/// 契约 §13 connectionTrace 的实测部分：mihomo 对该域名最近连接的真实匹配（MihomoClient.hostTrace，REVIEW-Q2 X-P1-13）。
public struct HostTraceInfo: Sendable, Hashable {
    public var host: String
    public var lastSeenAt: Int64
    public var connections: Int32
    public var totalBytes: Int64
    /// 实际命中的规则，如 "DOMAIN-SUFFIX,claude.ai"。
    public var rule: String
    /// 策略链，自顶层组到出口节点（["AI", "US Fixed IP", "US-Fixed-01"]）。
    public var chain: [String]
    /// 场景 id；直连 / 非场景策略为 nil。
    public var scene: String?
    /// 出口节点名；"DIRECT" = 直连，"REJECT" = 拦截。
    public var node: String
    public init(host: String, lastSeenAt: Int64, connections: Int32, totalBytes: Int64, rule: String,
                chain: [String], scene: String?, node: String) {
        self.host = host; self.lastSeenAt = lastSeenAt; self.connections = connections; self.totalBytes = totalBytes
        self.rule = rule; self.chain = chain; self.scene = scene; self.node = node
    }
    /// 顶层组与出口之间的中间组（"US Fixed IP"）；没有为 nil。
    public var via: String? {
        guard chain.count > 2 else { return nil }
        return chain.dropFirst().dropLast().joined(separator: " · ")
    }
}

/// 契约 §13 TraceOverride：该域名当前生效的覆写（hostOverride 读接口，用于轨迹页回填）。
public struct HostOverrideInfo: Sendable, Hashable {
    public var target: TraceTarget
    public var sceneId: String?
    public var persistent: Bool
    public init(target: TraceTarget, sceneId: String? = nil, persistent: Bool) {
        self.target = target; self.sceneId = sceneId; self.persistent = persistent
    }
}

// MARK: - §26 订阅覆写脚本

/// 契约 §26.a：脚本失败的类别（序列化名与核心 `override_invalid: <类别>: …` 一致）。
public enum OverrideScriptErrorKind: String, Sendable, Hashable, Codable, CaseIterable {
    case syntax, runtime, timeout, memory
    case badReturn = "bad_return"
    case rejected
    case tooLarge = "too_large"
    case invalidOutput = "invalid_output"
    case unsupported

    /// 从 `override_invalid: <类别>: <原文>` 里取类别（ZephyrError.message 里可能带外层包装）；认不出为 nil。
    public static func from(message: String) -> OverrideScriptErrorKind? {
        guard let r = message.range(of: "override_invalid:") else { return nil }
        let rest = message[r.upperBound...].drop(while: { $0 == " " })
        let name = rest.prefix(while: { $0.isLetter || $0 == "_" })
        return OverrideScriptErrorKind(rawValue: String(name))
    }
}

public struct OverrideScriptLog: Sendable, Hashable, Codable {
    /// debug / info / warn / error
    public var level: String
    public var message: String
    public init(level: String, message: String) { self.level = level; self.message = message }
}

/// 契约 §26.a：一次执行（试运行 / 设置 / 最近一次订阅更新）的记录。
public struct OverrideScriptRun: Sendable, Hashable, Codable {
    public var ok: Bool
    public var error: OverrideScriptErrorKind?
    /// 引擎原文，只进日志 / 折叠的错误详情。
    public var message: String?
    public var logs: [OverrideScriptLog]
    /// 脚本改了、执行后被恢复的顶层键（dns / tun / mode / 控制面…）。
    public var ignoredKeys: [String]
    public var durationMs: UInt32
    public var nodeCount: Int64
    public var diff: SubscriptionDiff?
    /// 生效正文，只有试运行填。
    public var outputYaml: String?
    public init(ok: Bool, error: OverrideScriptErrorKind? = nil, message: String? = nil, logs: [OverrideScriptLog] = [],
                ignoredKeys: [String] = [], durationMs: UInt32 = 0, nodeCount: Int64 = 0, diff: SubscriptionDiff? = nil,
                outputYaml: String? = nil) {
        self.ok = ok; self.error = error; self.message = message; self.logs = logs; self.ignoredKeys = ignoredKeys
        self.durationMs = durationMs; self.nodeCount = nodeCount; self.diff = diff; self.outputYaml = outputYaml
    }
}

// MARK: - §24 解锁检测

/// 契约 §24.a：服务自己的判定。partial = 如 Netflix 仅自制剧；undetermined = 挑战页 / WAF / 限流 / 网络错误 / 超时。
public enum UnlockVerdict: String, Sendable, Hashable, Codable, CaseIterable {
    case available, restricted, partial, undetermined
}

/// 由强到弱；officialList / inferred 在 UI 上标「推断」（§24.d）。
public enum UnlockBasis: String, Sendable, Hashable, Codable, CaseIterable {
    case serviceResponse, officialList, inferred, unknown
    /// 不是服务对这次请求的直接回应。
    public var isInferred: Bool { self == .officialList || self == .inferred }
}

public enum UnlockCategory: String, Sendable, Hashable, Codable { case ai, streaming }
public enum UnlockSurface: String, Sendable, Hashable, Codable { case web, app, api, cli, ide, stream }

public struct UnlockSpec: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var category: UnlockCategory
    public var surface: UnlockSurface
    public init(id: String, name: String, category: UnlockCategory, surface: UnlockSurface) {
        self.id = id; self.name = name; self.category = category; self.surface = surface
    }
}

/// 公开服务的请求与状态（已截断，不含凭据，§24.d 不脱敏）。
public struct UnlockEvidence: Sendable, Hashable, Codable {
    public var request: String
    public var observed: String
    public init(request: String, observed: String) { self.request = request; self.observed = observed }
}

public struct UnlockResult: Sendable, Hashable, Codable, Identifiable {
    public var id: String
    public var name: String
    public var category: UnlockCategory
    public var surface: UnlockSurface
    public var verdict: UnlockVerdict
    public var basis: UnlockBasis
    /// ISO 3166-1 alpha-2
    public var region: String?
    /// 服务给的原因，或无判定的原因（timeout / google_sorry）。
    public var reason: String?
    /// 提示语的稳定键（桌面 i18n `unlockNote_<key>`）。
    public var noteKey: String?
    public var evidence: [UnlockEvidence]
    public var elapsedMs: UInt64
    /// 规则最近一次在真实出口上确认的日期 YYYY-MM-DD。
    public var verifiedAt: String
    /// 规则可能已过期：UI 弱化显示。
    public var ruleStale: Bool
    public init(id: String, name: String, category: UnlockCategory, surface: UnlockSurface, verdict: UnlockVerdict,
                basis: UnlockBasis, region: String? = nil, reason: String? = nil, noteKey: String? = nil,
                evidence: [UnlockEvidence] = [], elapsedMs: UInt64 = 0, verifiedAt: String = "", ruleStale: Bool = false) {
        self.id = id; self.name = name; self.category = category; self.surface = surface; self.verdict = verdict
        self.basis = basis; self.region = region; self.reason = reason; self.noteKey = noteKey; self.evidence = evidence
        self.elapsedMs = elapsedMs; self.verifiedAt = verifiedAt; self.ruleStale = ruleStale
    }

    /// 部分检测时把新结果并入旧结果（核心 `recordUnlock` 整体覆盖，不合并，§24.b）：同 id 取新，顺序按 `order`（目录顺序），
    /// 目录里没有的旧结果丢弃。
    public static func merging(_ old: [UnlockResult], with fresh: [UnlockResult], order: [String]) -> [UnlockResult] {
        var byId: [String: UnlockResult] = [:]
        for r in old { byId[r.id] = r }
        for r in fresh { byId[r.id] = r }
        let known = order.isEmpty ? (old + fresh).map(\.id) : order
        var seen = Set<String>()
        return known.compactMap { id in
            guard seen.insert(id).inserted else { return nil }
            return byId[id]
        }
    }
}
