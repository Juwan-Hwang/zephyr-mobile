// ZephyrEngine —— contract/zephyr-engine.md v0 的 Swift 形态。
// 方法名、参数标签照抄契约；Stream = AsyncStream；全部方法线程安全，可在任意线程调用。
// 实现：ZephyrMock.MockEngine（确定性数据）、ZephyrCore.CoreEngine（UniFFI，仅 Apple 平台）。

import Foundation

public protocol ZephyrEngine: AnyObject, Sendable {

    // MARK: §1 连接与模式
    /// 立即发当前值，之后变化即发。
    func connectionState() -> AsyncStream<ConnectionState>
    /// 平台层先启动 VPN/NE，再调此方法。
    func connect() async throws
    func disconnect() async throws
    func setMode(mode: ProxyMode) async throws
    func setGlobalNode(id: NodeId) async throws -> ExitChange

    // MARK: §2 流量与用量
    /// 1 Hz；未连接时不发。
    func traffic() -> AsyncStream<TrafficSample>
    /// 迷你曲线回填，最多 300。
    func recentTraffic(seconds: Int32) -> [TrafficSample]
    func usageToday() async -> UsageSummary

    // MARK: §3 场景
    func scenes() -> AsyncStream<[Scene]>
    /// 场景出口自动探测的结果（契约 v0.2 场景自动切换）。只在隧道连接期间有事件；不支持的引擎返回立即结束的流。
    func sceneFailovers() -> AsyncStream<SceneFailoverNotice>
    /// 按延迟排序，最多 50。
    func sceneCandidates(sceneId: String, region: String?) async throws -> [NodeSummary]
    /// 漏斗计数（契约 §15.c）。`maxAgeMs ≤ 0` 不限新鲜度，`thresholdMs ≤ 0` 按 300；节点库未就绪等情况返回 nil（界面隐藏，不编造）。
    func nodeFunnel(maxAgeMs: Int64, thresholdMs: Int32) async -> NodeFunnel?
    /// 场景漏斗（契约 v0.7 §19.a）：只数该场景候选范围（当前节点所在地区 + §15.h 节点过滤）。场景未选节点时 poolSize = 0；
    /// 未知场景、节点库未就绪等返回 nil（首页迷你漏斗不画，退回「n 个可用」）。
    func sceneFunnel(sceneId: String, maxAgeMs: Int64, thresholdMs: Int32) async -> NodeFunnel?
    func previewSceneChange(sceneId: String, nodeId: NodeId) async throws -> ExitChange
    /// UI 支持"撤销"：再 apply 旧节点。
    func applySceneChange(sceneId: String, nodeId: NodeId) async throws
    func retestScene(sceneId: String) async throws -> Scene
    /// 契约 §15.h：预览场景节点过滤（“视频只用 4K 节点”）。未知场景抛 sceneNotFound。
    func previewSceneNodeFilter(sceneId: String, filter: SceneNodeFilter) async throws -> NodeFilterPreview
    /// 契约 §15.h：设置 / 清除（nil）场景节点过滤，持久化；不主动切走当前节点（§14.y）。
    /// 当前地区没有满足的节点时抛错，场景不变；Scene.nodeFilter 经 scenes() 推送。
    func setSceneNodeFilter(sceneId: String, filter: SceneNodeFilter?) async throws
    /// 契约 §14.z：来源分段（优选 = auto 立即换到最优；manual / subscriptionGroup 只记录）。
    func setSceneSource(sceneId: String, source: SceneSource) async throws
    /// 契约 §13：连接轨迹"本次连接 / 始终应用"。target = .unchanged 清除；persistent = false 只在本次运行有效。
    func overrideHost(host: String, target: TraceTarget, sceneId: String?, persistent: Bool) async throws
    /// 契约 §10 场景例外："Claude：US-Fixed-01"。只钉该应用，场景 selected 不变；nodeId = nil 删除例外。需重载。
    func setSceneException(sceneId: String, appId: String, nodeId: NodeId?) async throws

    // MARK: §4 策略组
    func policyGroups() -> AsyncStream<[PolicyGroup]>
    /// limit ≤ 500
    func groupMembers(group: String, offset: Int32, limit: Int32) async throws -> NodePage
    func selectInGroup(group: String, nodeId: NodeId) async throws
    /// 只测该组，结果经 latencyUpdates 推送。
    func testGroup(group: String) async throws

    // MARK: §5 节点库
    func nodeIndex() async -> NodeIndex
    /// "" = 全部；绝不扫全表。
    func queryNodes(query: String) async throws -> NodeQueryResult
    /// offset 为节点序号（不含分区头），limit ≤ 500。
    func nodeRows(token: Int64, offset: Int64, limit: Int32) async throws -> NodePage
    func node(id: NodeId) async throws -> NodeDetail
    /// 契约 §24：解锁检测目录（展示顺序）。
    func unlockCatalog() async -> [UnlockSpec]
    /// 该节点最近一次检测结果（未检测为空）。
    func unlockResults(nodeId: NodeId) async -> [UnlockResult]
    /// 经该节点出口检测；`ids` 空 = 全部。部分检测时结果并入旧结果后保存，返回合并后的整份（目录顺序）。
    /// 隧道未连接 → `not_running`（iOS 第一期，§24.d）；取消当前 Task 即取消检测（`cancelled`）。
    func runUnlockCheck(nodeId: NodeId, ids: [String]) async throws -> [UnlockResult]
    /// 只测可见行（UI 停止滚动 400ms 后调用），≤ 100 个。
    func testLatency(ids: [NodeId]) async
    func latencyUpdates() -> AsyncStream<[LatencyUpdate]>
    /// 契约 §15.d：按 scanTargets 选出该测的节点（未测优先、再按最旧），64 个一组测速，每组回来推一次进度；
    /// 测完或取消时结束。返回空 = 无需扫描（流立即结束）。query 同 queryNodes（全库用空串）。
    func scanLatency(query: String) -> AsyncStream<ScanProgress>

    // MARK: §6 规则
    func ruleStats() async -> RuleStats
    /// 域名或 IPv4/IPv6；O(len)。
    func testRule(input: String) async throws -> RuleTrace

    // MARK: §7 订阅与配置
    func subscriptions() -> AsyncStream<[Subscription]>
    func subscriptionsSummary() async -> SubscriptionsSummary
    /// file 时 payload = 文件内容。
    func importSubscription(source: ImportSource, payload: String) async throws -> Subscription
    func previewUpdate(id: String) async throws -> SubscriptionDiff
    func updateSubscription(id: String) async throws -> SubscriptionDiff
    func updateAll() async throws -> [SubscriptionDiff]
    /// 后台自动更新的一批（契约 §29.c：隧道运行中一批最多重载一次，且只在配置真的变了时）。
    /// 单个失败不影响其余，返回成功的；全部失败时抛第一个错误。
    func updateSubscriptions(ids: [String]) async throws -> [SubscriptionDiff]
    func deleteSubscription(id: String) async throws
    /// 契约 §22.a：设为生效订阅（移到列表第一位并落盘，其余相对顺序不变），返回调整后的列表。
    /// 隧道运行中随后用新的第一个订阅重写配置并热重载；不存在 → `subscription_not_found`。
    func setActiveSubscription(id: String) async throws -> [Subscription]
    /// 契约 §22.b：首页折叠的「错误详情」显示前的脱敏（折叠空白、URL 走 redactUrl、截断 240 字），
    /// 真实引擎调用核心 `redactDiagnostic`，平台不各自实现。
    func redactDiagnostic(text: String) -> String
    /// 契约 v0.13 §26：本构建是否带脚本引擎；false → 隐藏「覆写脚本」入口。
    func overrideScriptSupported() async -> Bool
    /// 契约 v0.14 §27.b：本构建可选的内核（总含 mihomo）。只有一项时设置页不显示内核选择。
    func availableKernels() async -> [KernelKind]
    /// 契约 §27.e ①：当前内核跑不了、渲染时被剔除的节点名（节点页灰显「当前内核不支持」）。mihomo 恒为空。
    func kernelUnsupportedNodes() async -> Set<String>
    /// 该订阅当前的覆写脚本源码；没有为 nil。
    func overrideScript(subscriptionId: String) async throws -> String?
    /// 最近一次物化时的执行记录（`ok == false` = 最近一次订阅更新时脚本失败、已跳过）；没有脚本为 nil。
    func overrideScriptStatus(subscriptionId: String) async -> OverrideScriptRun?
    /// 试运行（不落盘）：样本为该订阅的当前原始正文。脚本失败体现在返回值（`ok == false`），不抛错。
    func testOverrideScript(subscriptionId: String, source: String) async throws -> OverrideScriptRun
    /// 设置（`source` 为 nil / 空白 = 清除，返回 nil）：失败什么都不改，抛 `override_invalid`。
    /// 隧道运行中随后重写配置并热重载；重载失败则撤销这次设置并抛 `core_crashed`。
    func setOverrideScript(subscriptionId: String, source: String?) async throws -> OverrideScriptRun?

    // MARK: §8 连接、日志、设置
    /// 最多 200 条最新。
    func activeConnections() -> AsyncStream<[ConnectionInfo]>
    /// 契约 §13 轨迹实测：mihomo 对该域名最近连接的真实匹配；隧道未连接或无记录为 nil（UI 回落到 testRule 预测）。
    func hostTrace(host: String) async -> HostTraceInfo?
    /// 契约 §13 / §14：该域名当前生效的覆写；无覆写为 nil。
    func hostOverride(host: String) async -> HostOverrideInfo?
    func closeConnection(id: String) async throws
    func closeAll() async throws
    func logs(minLevel: LogLevel) -> AsyncStream<LogLine>
    func settings() -> AsyncStream<Settings>
    /// 全量写回。
    func updateSettings(patch: Settings) async throws
    func storage() async -> StorageInfo

    // MARK: §16.g ① 本地代理凭据（U9；不过 FFI，凭据存平台安全存储）
    /// "zephyr:<24 位>"（`LocalProxyCredential` 格式）；不存在则生成并保存后返回。
    func localProxyCredential() async -> String
    /// 换一个新密码并返回；隧道运行中且本地代理开启 + 需要密码时随后热重载。
    func resetLocalProxyCredential() async -> String

    // MARK: §9 命令搜索
    /// ≤ 8 条；空输入给"建议"。
    func commandSuggestions(input: String) async -> [CommandSuggestion]
}

// MARK: - 虚拟列表辅助（契约 §5 UI 约定）

public extension NodeQueryResult {
    /// 虚拟列表总行数 = total + sections.count（每个分区一行头）。
    var rowCount: Int64 { total + Int64(sections.count) }
}

/// 虚拟列表行号 → 分区头 / 节点序号。
public enum NodeListRow: Sendable, Hashable {
    /// 分区头：分区下标。
    case header(section: Int)
    /// 节点：分区下标、分区内序号、全局节点序号（nodeRows 的 offset）。
    case node(section: Int, indexInSection: Int64, ordinal: Int64)
}

public extension Array where Element == RegionSection {
    /// 行号 → (分区, 序号)，用 rowOffset 二分。row 越界返回 nil。
    func locate(row: Int64) -> NodeListRow? {
        guard !isEmpty, row >= 0 else { return nil }
        var lo = 0, hi = count - 1
        while lo < hi {
            let m = (lo + hi + 1) >> 1
            if self[m].rowOffset <= row { lo = m } else { hi = m - 1 }
        }
        let s = self[lo]
        let k = row - s.rowOffset
        if k == 0 { return .header(section: lo) }
        guard k - 1 < s.count else { return nil }
        // 节点序号 = rowOffset - 之前的头行数(lo) - 本头行(1) + k
        let ordinal = s.rowOffset - Int64(lo) + (k - 1)
        return .node(section: lo, indexInSection: k - 1, ordinal: ordinal)
    }
}

// MARK: - 契约 §13 / §14.z 新增方法的默认实现（Mock 未实现前不影响编译；CoreEngine 有真实实现）

public extension ZephyrEngine {
    /// 没有实现即取不到（首页迷你漏斗退回文字，不编造）。
    func sceneFunnel(sceneId: String, maxAgeMs: Int64, thresholdMs: Int32) async -> NodeFunnel? { nil }
    /// 只读事件流：没有实现即没有事件（Mock / 预览不探测）。
    func sceneFailovers() -> AsyncStream<SceneFailoverNotice> { AsyncStream { $0.finish() } }
    // 默认抛“不支持”，不再静默成功（UI 会提示失败而不是假装生效，REVIEW-Q2 P2）。
    func setSceneSource(sceneId: String, source: SceneSource) async throws {
        throw ZephyrError(code: .internal, message: "setSceneSource unsupported")
    }
    func overrideHost(host: String, target: TraceTarget, sceneId: String?, persistent: Bool) async throws {
        throw ZephyrError(code: .internal, message: "overrideHost unsupported")
    }
    func setSceneException(sceneId: String, appId: String, nodeId: NodeId?) async throws {
        throw ZephyrError(code: .internal, message: "setSceneException unsupported")
    }
    /// 只读查询：没有实现即“无数据”（Mock / 预览走 testRule 预测，分段从“不变”开始）。
    func hostTrace(host: String) async -> HostTraceInfo? { nil }
    func hostOverride(host: String) async -> HostOverrideInfo? { nil }
    /// 没有实现即不支持：抛错，UI 走错误横幅，不假装生效。
    func previewSceneNodeFilter(sceneId: String, filter: SceneNodeFilter) async throws -> NodeFilterPreview {
        throw ZephyrError(code: .internal, message: "previewSceneNodeFilter unsupported")
    }
    func setSceneNodeFilter(sceneId: String, filter: SceneNodeFilter?) async throws {
        throw ZephyrError(code: .internal, message: "setSceneNodeFilter unsupported")
    }
    /// 默认逐个 `updateSubscription`（Mock / 预览没有隧道，不涉及重载）。
    func updateSubscriptions(ids: [String]) async throws -> [SubscriptionDiff] {
        var out: [SubscriptionDiff] = []
        var firstError: Error?
        for id in ids {
            try Task.checkCancellation()
            do { out.append(try await updateSubscription(id: id)) } catch is CancellationError { throw CancellationError() } catch {
                if firstError == nil { firstError = error }
            }
        }
        if out.isEmpty, let firstError { throw firstError }
        return out
    }

    /// 没有实现即不支持覆写脚本（入口隐藏）。
    func overrideScriptSupported() async -> Bool { false }
    /// 没有实现即只有 mihomo（§27.h MockEngine 同）。
    func availableKernels() async -> [KernelKind] { [.mihomo] }
    func kernelUnsupportedNodes() async -> Set<String> { [] }
    func overrideScript(subscriptionId: String) async throws -> String? { nil }
    func overrideScriptStatus(subscriptionId: String) async -> OverrideScriptRun? { nil }
    func testOverrideScript(subscriptionId: String, source: String) async throws -> OverrideScriptRun {
        throw ZephyrError(code: .overrideInvalid, message: "override_invalid: unsupported: no script engine")
    }
    func setOverrideScript(subscriptionId: String, source: String?) async throws -> OverrideScriptRun? {
        throw ZephyrError(code: .overrideInvalid, message: "override_invalid: unsupported: no script engine")
    }
    /// 没有实现即没有解锁检测（入口隐藏）。
    func unlockCatalog() async -> [UnlockSpec] { [] }
    func unlockResults(nodeId: NodeId) async -> [UnlockResult] { [] }
    func runUnlockCheck(nodeId: NodeId, ids: [String]) async throws -> [UnlockResult] {
        throw ZephyrError(code: .internal, message: "unlock unsupported")
    }
    /// 没有实现即无需扫描。
    func scanLatency(query: String) -> AsyncStream<ScanProgress> { AsyncStream { $0.finish() } }
}
