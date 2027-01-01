// CoreEngine —— ZephyrEngine 的真实实现：节点库、规则、订阅、场景、存储走 Rust core-mobile（UniFFI，MobileCore）。
//
// 与 Android CoreEngine（apps/android/core-engine/.../CoreEngine.kt）同构：
//  - 核心有数据时走 MobileCore；没有数据或核心加载失败时，按 `mockData` 回落 MockEngine（Debug/演示）或给空状态（Release）。
//  - 平台只负责 HTTP 拉取订阅正文（URLSession），解析、清洗、存储、建库都在核心里。
//  - 连接、流量、策略组、连接列表等实时数据属于 PacketTunnel 里的 mihomo：有 `TunnelPort`（真机）时经它与
//    MihomoClient 读取（CoreEngine+Live.swift），否则转发 fallback（模拟器、单测）。
//  - UniFFI 调用是阻塞 FFI：一律放到 `work` 串行队列以外的并发队列执行，主线程不碰。
//
// 命名：本模块里不带前缀的 Scene/Subscription/NodePage… 是 UniFFI 生成的核心类型（本模块声明优先于导入）；
//       ZephyrKit 的同名领域类型一律写全 `ZephyrKit.X`。

import Foundation
import ZephyrKit
import ZephyrMock

public final class CoreEngine: ZephyrEngine, @unchecked Sendable {

    let core: MobileCore?
    private let fallback: any ZephyrEngine
    private let mockData: Bool
    let clock: @Sendable () -> Int64
    private let fetcher: @Sendable (URL) async throws -> FetchedBody
    /// 二进制下载（geosite.dat / geoip.dat）：(远端, 本地目标)。
    private let downloader: @Sendable (URL, URL) async throws -> Void
    private let queue = DispatchQueue(label: "com.juwanh.zephyr.core", qos: .userInitiated, attributes: .concurrent)
    /// §27.j：sing-box 外部资源的正文缓存（按 key，intervalSecs 内复用）。
    let singboxResources = SingboxResources()
    /// §27.e ①：最近一次 sing-box 渲染剔除的节点名（用 `locked` 读写）；写 mihomo 配置时清空。
    var singboxDropped: Set<String> = []
    /// 每次 writeTunnelConfig +1（用 `locked`）；渲染完成时已有更新的写入开始 → 本次不落盘，避免旧内核的配置 / 标记盖掉新的。
    var configGeneration: UInt64 = 0
    private let lock = NSLock()

    // 受 lock 保护
    private var nodesReady: Bool?
    private var rulesReady: Bool?
    private var queries: [UInt64: String] = [:]
    private var remapped: [UInt64: UInt64] = [:]
    private var queryOrder: [UInt64] = []
    private var subsWatchers: [UUID: AsyncStream<[ZephyrKit.Subscription]>.Continuation] = [:]
    private var sceneWatchers: [UUID: AsyncStream<[ZephyrKit.Scene]>.Continuation] = [:]
    /// 场景快照序号：每次读取前取号，发布时只接受比已发布更新的号，
    /// 避免轮询中途读到的旧快照在 bumpScenes 发布新状态后再覆盖回去（PR #38 评审）。
    private var sceneReadSeq = 0
    private var scenePublishedSeq = 0
    var latencyWatchers: [UUID: AsyncStream<[LatencyUpdate]>.Continuation] = [:]
    private var settingsWatchers: [UUID: AsyncStream<ZephyrKit.Settings>.Continuation] = [:]
    /// App 自己的日志（连接失败原因等，#1 ③）：最近 `appLogCapacity` 条 + 实时订阅者。
    private var appLogLines: [LogLine] = []
    private var appLogWatchers: [UUID: AsyncStream<LogLine>.Continuation] = [:]
    static let appLogCapacity = 100
    private var globalWatchers: [UUID: AsyncStream<Void>.Continuation] = [:]
    private var cachedSettings: ZephyrKit.Settings?
    private let settingsURL: URL
    private var samples: [TrafficSample] = []
    /// 流量流的共享上游（AppModel / SharedStatePublisher 共用一次轮询）。
    let trafficBroadcast = SharedBroadcast<TrafficSample>()
    /// 场景与连接状态是状态流：App 内多处订阅（AppModel、SharedStatePublisher、LibraryModel…）共享同一个上游，
    /// 场景只有一份 5 s 轮询（REVIEW-Q2 X-P1-3）；晚到者立即拿到最新值。
    let sceneBroadcast = SharedBroadcast<[ZephyrKit.Scene]>(replayLatest: true)
    let connectionBroadcast = SharedBroadcast<ConnectionState>(replayLatest: true)
    /// 场景出口探测的共享上游：无论几处订阅只跑一份探测循环。
    let failoverBroadcast = SharedBroadcast<SceneFailoverNotice>()
    let failoverState = FailoverState()
    private var members: [NodeId: String] = [:]

    /// 真机的系统隧道；nil = 模拟器 / 单测，实时数据走 fallback。
    let tunnel: (any TunnelPort)?
    /// 本地代理凭据的存处（§16.g ①）：`.standard` = 钥匙串；单测传自定义 suite（不碰钥匙串）。
    let credentialDefaults: UserDefaults

    /// 核心是否已加载（不代表已有数据）。
    public var isNative: Bool { core != nil }

    /// 核心为空时是否用 MockEngine 的确定性数据顶上（#1 A 真机结论 ①）：
    /// 演示模式总是；原生核心没加载起来时只在 Debug（Release 显示不可用页，绝不展示假数据）；
    /// 原生核心正常时只在 Debug 的模拟器上（真机 Debug 包也显示真实的空状态 / 空用量）。
    public static func usesMockData(debug: Bool, simulator: Bool, demo: Bool, nativeLoaded: Bool) -> Bool {
        if demo { return true }
        guard debug else { return false }
        return nativeLoaded ? simulator : true
    }

    /// 本实例是否在用 mock 兜底。
    public var usesMockData: Bool { mockData }

    public struct FetchedBody: Sendable {
        public var body: String
        public var userInfo: String?
        public var fileName: String?
        public init(body: String, userInfo: String? = nil, fileName: String? = nil) {
            self.body = body; self.userInfo = userInfo; self.fileName = fileName
        }
    }

    /// - Parameters:
    ///   - dataDir: 核心数据目录（nodes.*.zn、rules/、subs/ …）。nil = 默认 Application Support/zephyr-core。
    ///   - mockData: 核心为空时是否用 MockEngine 的确定性数据顶上（Debug/演示 true，Release false）。
    public init(dataDir: URL? = nil,
                fallback: (any ZephyrEngine)? = nil,
                mockData: Bool = false,
                clock: @escaping @Sendable () -> Int64 = { ZFormat.nowMillis() },
                fetcher: (@Sendable (URL) async throws -> FetchedBody)? = nil,
                downloader: (@Sendable (URL, URL) async throws -> Void)? = nil,
                tunnel: (any TunnelPort)? = nil,
                credentialDefaults: UserDefaults = .standard) {
        let dir = dataDir ?? CoreEngine.defaultDataDir()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.core = try? MobileCore(dataDir: dir.path)
        self.settingsURL = dir.appendingPathComponent("settings.json")
        self.fallback = fallback ?? MockEngine(clock: .live)
        self.mockData = mockData
        self.clock = clock
        self.fetcher = fetcher ?? CoreEngine.httpFetch
        self.downloader = downloader ?? CoreEngine.httpDownload
        self.tunnel = tunnel
        self.credentialDefaults = credentialDefaults
        // 契约 §15.e：核心的测速有效期进程内有效，启动时按设置下发（设置变更时在 updateSettings 里再下发）。
        core?.setLatencyTtlHours(hours: UInt32(max(1, loadSettings().latencyTtlHours)))
    }

    func now() -> Int64 { clock() }

    /// 最近 300 s 的流量样本（recentTraffic 用）。
    func remember(_ s: TrafficSample) {
        locked {
            samples.append(s)
            if samples.count > 300 { samples.removeFirst(samples.count - 300) }
        }
    }

    func rememberMembers(_ pairs: [(NodeId, String)]) {
        locked { for (id, name) in pairs { members[id] = name } }
    }

    func memberName(_ id: NodeId) -> String? { locked { members[id] } }

    public static func defaultDataDir() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return base.appendingPathComponent("zephyr-core", isDirectory: true)
    }

    // MARK: - 基础设施

    /// 在后台队列执行阻塞 FFI，并把 MobileError 映射为 ZephyrError。
    func run<T: Sendable>(_ notFound: ErrorCode = .nodeNotFound, _ body: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { (k: CheckedContinuation<T, Error>) in
            queue.async {
                do { k.resume(returning: try body()) } catch let e as MobileError {
                    k.resume(throwing: CoreEngine.map(e, notFound: notFound))
                } catch {
                    k.resume(throwing: error)
                }
            }
        }
    }

    private func runQuiet<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (k: CheckedContinuation<T, Never>) in queue.async { k.resume(returning: body()) } }
    }

    static func map(_ e: MobileError, notFound: ErrorCode = .nodeNotFound) -> ZephyrError {
        let message = "\(e)"
        switch e {
        case .NotFound: return ZephyrError(code: notFound, message: message)
        case .SceneNotFound: return ZephyrError(code: .sceneNotFound, message: message)
        case .Invalid, .RuleInputInvalid: return ZephyrError(code: .ruleInputInvalid, message: message)
        case .SubscriptionInvalid: return ZephyrError(code: .subscriptionInvalid, message: message)
        case .SubscriptionNotFound: return ZephyrError(code: .subscriptionNotFound, message: message)
        case .NotRunning: return ZephyrError(code: .notRunning, message: message)
        case .Cancelled: return ZephyrError(code: .cancelled, message: message)
        default: return ZephyrError(code: .internal, message: message)
        }
    }

    func locked<T>(_ body: () -> T) -> T { lock.lock(); defer { lock.unlock() }; return body() }

    /// 导入 / 更新 / 删除订阅后：节点库与规则层的就绪缓存都作废（删光订阅后规则页不能还停在“已就绪”，#1 ①）。
    private func invalidateLibrary() { locked { nodesReady = nil; rulesReady = nil } }

    /// 核心没有节点数据时的回落：只有 Debug / 演示（mockData）才用 MockEngine 的确定性数据，
    /// Release 抛出明确错误，绝不把假数据当真的写给用户（REVIEW-Q2 X-P0-2）。
    private func demo<T>(_ code: ErrorCode, _ body: () async throws -> T) async throws -> T {
        guard mockData else { throw ZephyrError(code: code, message: "节点库为空") }
        return try await body()
    }

    /// 有节点数据时返回核心，否则 nil（调用方回落）。
    func nodes() async -> MobileCore? {
        guard let c = core else { return nil }
        if let ready = locked({ nodesReady }) { return ready ? c : nil }
        let ok = await runQuiet { ((try? c.nodeIndex())?.total ?? 0) > 0 }
        locked { nodesReady = ok }
        return ok ? c : nil
    }

    private func rules() async -> MobileCore? {
        guard let c = core else { return nil }
        if locked({ rulesReady }) == true { return c }
        // 只缓存"已就绪"：导入订阅后核心会编译订阅规则层，之后必须能看到。
        let ok = await runQuiet { c.ruleStats().total > 0 }
        if ok { locked { rulesReady = true } }
        return ok ? c : nil
    }

    // MARK: - §1 连接与模式（VPN 生命周期属 PacketTunnel；此处转发）

    public func connectionState() -> AsyncStream<ConnectionState> {
        if let t = tunnel {
            return connectionBroadcast.subscribe { [weak self] in
                guard let self else { return AsyncStream { $0.finish() } }
                return self.liveConnectionState(t)
            }
        }
        return fallback.connectionState()
    }

    /// 隧道状态 + 全局出口节点：扩展写的状态里没有 globalNodeId，冷启动后全局卡会没有节点（REVIEW-Q2 X-P1）。
    /// 全局模式下由核心补上 globalNode()；setGlobalNode 后用 globalWatchers 重发一次。
    private func liveConnectionState(_ t: any TunnelPort) -> AsyncStream<ConnectionState> {
        guard let c = core else { return t.states() }
        let id = UUID()
        let (nudges, nudge) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        locked { globalWatchers[id] = nudge }
        return AsyncStream(bufferingPolicy: .bufferingNewest(1)) { k in
            let latest = LockedBox<ConnectionState?>(nil)
            let enrich: @Sendable (ConnectionState) -> ConnectionState = { s in
                var s = s
                if s.mode == .global { s.globalNodeId = c.globalNode() } else { s.globalNodeId = nil }
                return s
            }
            let states = Task { [weak self] in
                var logged: ZephyrError?
                for await s in t.states() {
                    latest.set(s)
                    k.yield(enrich(s))
                    // 扩展启动失败（内核起不来等）：原因进日志页，同一个失败只记一次（#1 ③）。
                    if s.status == .failed, let e = s.error, e != logged {
                        logged = e
                        self?.appLog(.error, CoreEngine.failureLine(e))
                    } else if s.status == .connected {
                        logged = nil
                    }
                }
                k.finish()
            }
            let renudge = Task {
                for await _ in nudges {
                    if let s = latest.get() { k.yield(enrich(s)) }
                }
            }
            k.onTermination = { [weak self] _ in
                states.cancel(); renudge.cancel(); nudge.finish()
                self?.locked { _ = self?.globalWatchers.removeValue(forKey: id) }
            }
        }
    }
    public func connect() async throws {
        if let t = tunnel { return try await liveConnect(t) }
        try await fallback.connect()
    }
    public func disconnect() async throws {
        if let t = tunnel { return try await t.stop() }
        try await fallback.disconnect()
    }
    public func setMode(mode: ZephyrKit.ProxyMode) async throws {
        if let t = tunnel { return try await t.setMode(mode) }
        try await fallback.setMode(mode: mode)
    }
    /// 全局模式出口：核心记下节点（不在配置里则需重载），然后总是在 mihomo 的 GLOBAL 组里选中它。
    public func setGlobalNode(id: NodeId) async throws -> ZephyrKit.ExitChange {
        guard let c = await nodes() else { return try await demo(.nodeNotFound) { try await fallback.setGlobalNode(id: id) } }
        let x = try await run(.nodeNotFound) { try c.previewGlobalChange(nodeId: id) }
        let apply = try await run(.nodeNotFound) { try c.setGlobalNode(nodeId: id) }
        if let t = tunnel {
            // reloadTunnelIfRunning 自己处理已连接 / 连接中；选择出口在连上后执行（连接中排队）
            if apply.needsReload { await reloadTunnelIfRunning(t) }
            let sock = t.controllerSocketPath, group = apply.group, member = apply.member
            let select: @Sendable () async -> Void = { [weak self] in
                _ = try? await self?.mihomo(sock) { try $0.selectInGroup(group: group, member: member) }
            }
            switch await t.currentStatus() {
            case .connected: await select()
            case .connecting: afterConnect(t, select)
            default: break
            }
        }
        for w in locked({ Array(globalWatchers.values) }) { w.yield() }
        return ZephyrKit.ExitChange(sceneId: nil, fromRegion: x.fromRegion ?? "", fromIp: x.fromIp, toRegion: x.toRegion,
                                    toIp: x.toIp, affectedApps: x.affectedApps, unchangedApps: x.unchangedApps)
    }

    // MARK: - §2 流量与用量

    public func traffic() -> AsyncStream<TrafficSample> {
        if let t = tunnel { return liveTraffic(t) }
        return fallback.traffic()
    }
    public func recentTraffic(seconds: Int32) -> [TrafficSample] {
        guard tunnel != nil else { return fallback.recentTraffic(seconds: seconds) }
        let since = clock() - Int64(seconds) * 1000
        return locked { samples.filter { $0.at >= since } }
    }
    /// 今日用量：字节与在线时长来自扩展的账本（UsageLedger）；地区数 = 当前各场景/全局出口的不同地区；
    /// 最快 = 延迟缓存里有效期内（设置“延迟结果保留”）最快的节点。
    public func usageToday() async -> UsageSummary {
        // 没有系统隧道（模拟器、单测）：只有 mock 兜底时才给演示用量，否则是真实的空用量（#1 ①）。
        guard let t = tunnel else { return mockData ? await fallback.usageToday() : CoreEngine.emptyUsage }
        let ledger = await t.usageToday()
        let hourly = ledger?.hourly ?? Array(repeating: 0, count: 24)
        var regions = Set((try? await readScenes())?.compactMap { $0.selected.region.isEmpty ? nil : $0.selected.region } ?? [])
        var fastest: Int32?
        if let c = core {
            let now = clock()
            let fresh = latencyFreshMillis
            let top = await runQuiet { (try? c.fastestNodes(query: "", limit: 1, nowMillis: now, maxAgeMillis: fresh)) ?? [] }
            fastest = top.first.map(\.latencyMs).flatMap { $0 >= 0 ? $0 : nil }   // #1 A 20:43：超时（< 0）不算最快，0 ms 合法
            if let g = c.globalNode(), let r = try? await run(.nodeNotFound, { try c.nodeDetail(id: g) }) { regions.insert(r.row.region) }
        }
        return UsageSummary(todayBytes: hourly.reduce(0, +), regionsToday: Int32(regions.count),
                            onlineMillisToday: ledger?.onlineMillis ?? 0, fastestLatencyMs: fastest, hourly: hourly)
    }

    static let emptyUsage = UsageSummary(todayBytes: 0, regionsToday: 0, onlineMillisToday: 0, fastestLatencyMs: nil,
                                         hourly: Array(repeating: 0, count: 24))

    // MARK: - §3 场景

    public func scenes() -> AsyncStream<[ZephyrKit.Scene]> {
        guard core != nil else { return mockData ? fallback.scenes() : CoreEngine.just([]) }
        return sceneBroadcast.subscribe { [weak self] in
            guard let self else { return AsyncStream { $0.finish() } }
            return self.pollScenes()
        }
    }

    /// 场景上游：只由 sceneBroadcast 在 0→1 个订阅者时创建一次。
    /// 每轮重新检查节点库（导入 / 更新 / 删除订阅会作废缓存）：有数据就轮询真实场景；没有时 mock 兜底（仅 Debug 模拟器 / 演示）
    /// 转发 MockEngine 的场景，否则给空数组。此前 mock 只在开头判断一次，导入订阅后首页永远停在假场景（#1 ①）。
    private func pollScenes() -> AsyncStream<[ZephyrKit.Scene]> {
        let id = UUID()
        let (stream, cont) = AsyncStream<[ZephyrKit.Scene]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        locked { sceneWatchers[id] = cont }
        let task = Task { [weak self] in
            guard let self else { return }
            var last: [ZephyrKit.Scene]?
            var mock: Task<Void, Never>?
            defer { mock?.cancel() }
            while !Task.isCancelled {
                if await self.nodes() != nil {
                    if let m = mock { m.cancel(); mock = nil; last = nil }   // 真数据来了：停掉 mock，下一份真实快照一定发布
                    let seq = self.locked { () -> Int in self.sceneReadSeq += 1; return self.sceneReadSeq }
                    if let v = try? await self.readScenes(), v != last {
                        let fresh = self.locked { () -> Bool in
                            guard seq > self.scenePublishedSeq else { return false }
                            self.scenePublishedSeq = seq
                            cont.yield(v)
                            return true
                        }
                        if fresh { last = v }
                    }
                    try? await Task.sleep(nanoseconds: 5_000_000_000)
                } else if self.mockData {
                    if mock == nil {
                        last = nil
                        let fallback = self.fallback
                        mock = Task { for await v in fallback.scenes() { if Task.isCancelled { break }; cont.yield(v) } }
                    }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                } else {
                    // 空库先给空数组；之后每轮重新检查节点库（首次导入订阅会作废缓存），有数据就恢复轮询（REVIEW-Q2 X-P1）。
                    if last != [] { last = []; cont.yield([]) }
                    try? await Task.sleep(nanoseconds: 1_500_000_000)
                }
            }
        }
        cont.onTermination = { [weak self] _ in task.cancel(); self?.locked { _ = self?.sceneWatchers.removeValue(forKey: id) } }
        return stream
    }

    private func readScenes() async throws -> [ZephyrKit.Scene] {
        guard let c = core else { return [] }
        let now = clock()
        return try await run(.sceneNotFound) { try c.scenes(nowMillis: now) }.map(CoreEngine.scene)
    }

    func bumpScenes() async {
        let seq = locked { () -> Int in sceneReadSeq += 1; return sceneReadSeq }
        guard let v = try? await readScenes() else { return }
        locked {
            guard seq > scenePublishedSeq else { return }   // 更新的读取已发布
            scenePublishedSeq = seq
            for c in sceneWatchers.values { c.yield(v) }
        }
    }

    public func sceneCandidates(sceneId: String, region: String?) async throws -> [NodeSummary] {
        guard let c = await nodes() else { return mockData ? try await fallback.sceneCandidates(sceneId: sceneId, region: region) : [] }
        let now = clock()
        return try await run(.sceneNotFound) { try c.sceneCandidates(sceneId: sceneId, region: region, nowMillis: now) }
            .map { r in var s = CoreEngine.row(r.row); s.latencyMs = CoreEngine.latency(r.latencyMs); return s }
    }

    /// 契约 §15.c。节点库未就绪或核心报错时返回 nil（场景 sheet 隐藏漏斗数据，不编造）。
    public func nodeFunnel(maxAgeMs: Int64, thresholdMs: Int32) async -> ZephyrKit.NodeFunnel? {
        guard let c = await nodes() else { return mockData ? await fallback.nodeFunnel(maxAgeMs: maxAgeMs, thresholdMs: thresholdMs) : nil }
        let now = clock()
        return await runQuiet { () -> ZephyrKit.NodeFunnel? in
            guard let f = try? c.nodeFunnel(nowMillis: now, maxAgeMillis: maxAgeMs, thresholdMs: thresholdMs) else { return nil }
            return ZephyrKit.NodeFunnel(sourceCount: Int(f.sourceCount), poolSize: Int(f.poolSize), tested: Int(f.tested),
                                        reachable: Int(f.reachable), underThreshold: Int(f.underThreshold), thresholdMs: Int(f.thresholdMs))
        }
    }

    /// 契约 v0.7 §19.a。场景未知 / 节点库未就绪 / 核心报错时返回 nil（首页迷你漏斗退回文字）。
    public func sceneFunnel(sceneId: String, maxAgeMs: Int64, thresholdMs: Int32) async -> ZephyrKit.NodeFunnel? {
        guard let c = await nodes() else {
            return mockData ? await fallback.sceneFunnel(sceneId: sceneId, maxAgeMs: maxAgeMs, thresholdMs: thresholdMs) : nil
        }
        let now = clock()
        return await runQuiet { () -> ZephyrKit.NodeFunnel? in
            guard let f = try? c.sceneFunnel(sceneId: sceneId, nowMillis: now, maxAgeMillis: maxAgeMs, thresholdMs: thresholdMs) else { return nil }
            return ZephyrKit.NodeFunnel(sourceCount: Int(f.sourceCount), poolSize: Int(f.poolSize), tested: Int(f.tested),
                                        reachable: Int(f.reachable), underThreshold: Int(f.underThreshold), thresholdMs: Int(f.thresholdMs))
        }
    }

    public func previewSceneChange(sceneId: String, nodeId: NodeId) async throws -> ZephyrKit.ExitChange {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.previewSceneChange(sceneId: sceneId, nodeId: nodeId) } }
        let x = try await run(.sceneNotFound) { try c.previewSceneChange(sceneId: sceneId, nodeId: nodeId) }
        return CoreEngine.exitChange(x)
    }

    /// 契约 §15.h：场景节点过滤预览。新鲜度同 setLatencyTtlHours（核心按 nowMillis 判断）。
    public func previewSceneNodeFilter(sceneId: String, filter: ZephyrKit.SceneNodeFilter) async throws -> ZephyrKit.NodeFilterPreview {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.previewSceneNodeFilter(sceneId: sceneId, filter: filter) } }
        let now = clock()
        let p = try await run(.sceneNotFound) { try c.previewSceneNodeFilter(sceneId: sceneId, filter: CoreEngine.filter(filter), nowMillis: now) }
        return ZephyrKit.NodeFilterPreview(matching: Int(p.matching), total: Int(p.total), poolMatching: Int64(clamping: p.poolMatching),
                                           currentKept: p.currentKept, suggested: p.suggested.map(CoreEngine.row),
                                           change: p.change.map(CoreEngine.exitChange))
    }

    /// 契约 §15.h：只改之后的候选与自动选点，不切当前节点；nodeFilter 随 scenes() 推送。
    public func setSceneNodeFilter(sceneId: String, filter: ZephyrKit.SceneNodeFilter?) async throws {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.setSceneNodeFilter(sceneId: sceneId, filter: filter) } }
        let f = filter.map(CoreEngine.filter)
        try await run(.sceneNotFound) { try c.setSceneNodeFilter(sceneId: sceneId, filter: f) }
        await bumpScenes()
    }

    public func applySceneChange(sceneId: String, nodeId: NodeId) async throws {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.applySceneChange(sceneId: sceneId, nodeId: nodeId) } }
        let now = clock()
        // 回滚要用原来源：applySceneChange 会把来源改成 manual（#367）。
        let oldSource = try? await run(.sceneNotFound) { try c.scenes(nowMillis: now).first(where: { $0.id == sceneId })?.source }
        let apply = try await run(.sceneNotFound) { try c.applySceneChange(sceneId: sceneId, nodeId: nodeId, nowMillis: now) }
        await bumpScenes()
        // 隧道运行中：成员在组内 → 控制口热切换；否则重写配置并让扩展热重载（契约 §14.x）。
        // 已连接时热切换 / 重载失败按 §16.b③ 回滚核心里的选择再抛出；连接中排队，未连接只写配置。
        guard let t = tunnel else { return }
        let st = await t.currentStatus()
        let sock = t.controllerSocketPath, group = apply.group, member = apply.member
        do {
            if apply.needsReload {
                try await reloadTunnelChecked(t)
            } else if st == .connected {
                try await mihomo(sock) { try $0.selectInGroup(group: group, member: member) }
            } else if st == .connecting {
                afterConnect(t) { [weak self] in _ = try? await self?.mihomo(sock) { try $0.selectInGroup(group: group, member: member) } }
            }
        } catch {
            appLog(.error, "scene change failed, rollback: \(error)")
            await rollbackSceneChange(c, sceneId: sceneId, previous: apply.previous, source: oldSource)
            if apply.needsReload { await reloadTunnelIfRunning(t) }
            await bumpScenes()
            throw error
        }
    }

    /// §16.b③ 场景切换回滚：有原节点 → 写回原节点；首次选择（previous == nil）→ `clearSceneSelection` 回到“未选”。
    /// 两种情况都再用 `setSceneSourceQuiet` 写回原来源（Quiet：Auto 不会因此立刻换点，#359）。尽力而为，失败只记日志。
    func rollbackSceneChange(_ c: MobileCore, sceneId: String, previous: UInt64?, source: SceneSource?) async {
        let clock = self.clock
        do {
            try await run(.sceneNotFound) {
                if let prev = previous {
                    _ = try c.applySceneChange(sceneId: sceneId, nodeId: prev, nowMillis: clock())
                } else {
                    _ = try c.clearSceneSelection(sceneId: sceneId)
                }
                if let source { try c.setSceneSourceQuiet(sceneId: sceneId, source: source) }
            }
        } catch {
            appLog(.error, "scene rollback failed: \(error)")
        }
    }

    /// 重测（契约 §14.z）：隧道在跑时经 VPN 真实探测——出口用 Cloudflare trace，服务用 probe 地址；
    /// 请求按域名走规则，测到的就是该场景（含应用例外）真正的出口。隧道没在跑时只返回缓存。
    public func retestScene(sceneId: String) async throws -> ZephyrKit.Scene {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.retestScene(sceneId: sceneId) } }
        if let t = tunnel, await isTunnelConnected(t) {
            let exitURL = try await run(.sceneNotFound) { try c.sceneExitProbe(sceneId: sceneId) }
            let targets = try await run(.sceneNotFound) { try c.sceneProbeTargets(sceneId: sceneId) }
            let session = CoreEngine.probeSession
            let now = clock
            await withTaskGroup(of: Void.self) { g in
                if let u = exitURL.flatMap(URL.init(string:)) {
                    g.addTask {
                        guard let (data, _) = try? await session.data(from: u) else { return }
                        _ = try? c.reportSceneTrace(sceneId: sceneId, body: String(decoding: data, as: UTF8.self), nowMillis: now())
                    }
                }
                for target in targets {
                    guard let u = URL(string: target.url) else { continue }
                    g.addTask {
                        var req = URLRequest(url: u)
                        req.httpMethod = "HEAD"
                        // 能拿到任何 HTTP 响应（含 403 地区限制页以外的）即视为可达；超时/连接失败为不可用。
                        let ok: Bool
                        if let (_, resp) = try? await session.data(for: req), let h = resp as? HTTPURLResponse {
                            ok = h.statusCode < 500 && h.statusCode != 403
                        } else {
                            ok = false
                        }
                        _ = try? c.reportSceneService(sceneId: sceneId, appId: target.appId, ok: ok, nowMillis: now())
                    }
                }
            }
        }
        guard let s = try await readScenes().first(where: { $0.id == sceneId }) else {
            throw ZephyrError(code: .sceneNotFound, message: sceneId)
        }
        await bumpScenes()
        return s
    }

    static let probeSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 6
        cfg.timeoutIntervalForResource = 8
        cfg.waitsForConnectivity = false
        cfg.requestCachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        return URLSession(configuration: cfg)
    }()

    public func setSceneSource(sceneId: String, source: ZephyrKit.SceneSource) async throws {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.setSceneSource(sceneId: sceneId, source: source) } }
        let src: SceneSource = switch source { case .auto: .auto; case .manual: .manual; case .subscriptionGroup: .subscriptionGroup }
        let now = clock()
        let apply = try await run(.sceneNotFound) { try c.setSceneSource(sceneId: sceneId, source: src, nowMillis: now) }
        await bumpScenes()
        if let apply, let t = tunnel {
            if apply.needsReload {
                await reloadTunnelIfRunning(t)
            } else {
                try? await mihomo(t.controllerSocketPath) { try $0.selectInGroup(group: apply.group, member: apply.member) }
            }
        }
    }

    public func overrideHost(host: String, target: ZephyrKit.TraceTarget, sceneId: String?, persistent: Bool) async throws {
        guard let c = core else { return try await demo(.internal) { try await fallback.overrideHost(host: host, target: target, sceneId: sceneId, persistent: persistent) } }
        let tt: TraceTarget = switch target { case .unchanged: .unchanged; case .direct: .direct; case .scene: .scene }
        try await run(.ruleInputInvalid) { try c.overrideHost(host: host, target: tt, sceneId: sceneId, persistent: persistent) }
        await bumpScenes()
        if let t = tunnel { await reloadTunnelIfRunning(t) }
    }

    /// 契约 §10 / §16.d：单服务例外（"Gemini 走日本"）。改完需重载（同 overrideHost）。
    public func setSceneException(sceneId: String, appId: String, nodeId: NodeId?) async throws {
        guard let c = await nodes() else { return try await demo(.sceneNotFound) { try await fallback.setSceneException(sceneId: sceneId, appId: appId, nodeId: nodeId) } }
        try await run(.sceneNotFound) { try c.setSceneException(sceneId: sceneId, appId: appId, nodeId: nodeId) }
        await bumpScenes()
        if let t = tunnel { await reloadTunnelIfRunning(t) }
    }

    /// 该域名当前生效的覆写（核心 hostOverride），轨迹页分段回填用。
    public func hostOverride(host: String) async -> HostOverrideInfo? {
        guard let c = core else { return nil }
        let h = host
        return await runQuiet {
            c.hostOverride(host: h).map { o in
                let target: ZephyrKit.TraceTarget = switch o.target { case .unchanged: .unchanged; case .direct: .direct; case .scene: .scene }
                return HostOverrideInfo(target: target, sceneId: o.sceneId, persistent: o.persistent)
            }
        }
    }

    /// 轨迹实测（REVIEW-Q2 X-P1-13）：mihomo 对该域名最近连接的真实规则与策略链；未连接 / 无记录为 nil。
    public func hostTrace(host: String) async -> HostTraceInfo? {
        guard let t = tunnel, await isTunnelConnected(t) else { return nil }
        let h = host
        return try? await mihomo(t.controllerSocketPath) { m in
            let x = try m.hostTrace(host: h)
            return HostTraceInfo(host: x.host, lastSeenAt: x.lastSeenAt, connections: x.connections, totalBytes: x.totalBytes,
                                 rule: x.rule, chain: x.chain, scene: x.scene, node: x.node)
        }
    }

    // MARK: - §4 策略组（mihomo 实时数据，在 PacketTunnel）

    public func policyGroups() -> AsyncStream<[ZephyrKit.PolicyGroup]> {
        if let t = tunnel { return livePolicyGroups(t) }
        return mockData ? fallback.policyGroups() : CoreEngine.just([])
    }
    public func groupMembers(group: String, offset: Int32, limit: Int32) async throws -> ZephyrKit.NodePage {
        if let t = tunnel { return try await liveGroupMembers(t, group: group, offset: offset, limit: limit) }
        return try await fallback.groupMembers(group: group, offset: offset, limit: limit)
    }
    public func selectInGroup(group: String, nodeId: NodeId) async throws {
        if let t = tunnel { return try await liveSelect(t, group: group, nodeId: nodeId) }
        try await fallback.selectInGroup(group: group, nodeId: nodeId)
    }
    public func testGroup(group: String) async throws {
        if let t = tunnel { return try await liveTestGroup(t, group: group) }
        try await fallback.testGroup(group: group)
    }

    // MARK: - §5 节点库

    /// 契约 §18.a：`latency.threshold-slow`；不影响 `reachable`。
    static let reachableThresholdMs: Int32 = 200

    public func nodeIndex() async -> ZephyrKit.NodeIndex {
        guard let c = await nodes() else {
            return mockData ? await fallback.nodeIndex() : ZephyrKit.NodeIndex(total: 0, sections: [], testedCount: 0)
        }
        guard let i = try? await run(.nodeNotFound, { try c.nodeIndex() }) else { return ZephyrKit.NodeIndex(total: 0, sections: [], testedCount: 0) }
        let fresh = latencyFreshMillis
        let tested = await runQuiet { c.testedCount(nowMillis: self.clock(), maxAgeMillis: fresh) }
        // 契约 §18.a：同一有效期再调一次 nodeFunnel；失败只让 reachableCount 为 nil（判断句退回「已检测 N」），不让索引失败。
        // thresholdMs 不影响 reachable，传 latency.threshold-slow = 200。
        let f = await nodeFunnel(maxAgeMs: fresh, thresholdMs: CoreEngine.reachableThresholdMs)
        return ZephyrKit.NodeIndex(total: Int64(i.total), sections: i.sections.map(CoreEngine.section), testedCount: Int64(tested),
                                   reachableCount: f.map { Int64($0.reachable) }, funnelTested: f.map { Int64($0.tested) })
    }

    /// 记录 token → 查询（过期 token 重建用）。只留最近 64 个，避免每次搜索都让两张表无限增长（REVIEW-Q2 P2）。
    private func rememberQuery(token: UInt64, query: String, replacing original: UInt64? = nil) {
        locked {
            queries[token] = query
            if let original { remapped[original] = token }
            queryOrder.append(token)
            while queryOrder.count > 64 {
                let old = queryOrder.removeFirst()
                queries.removeValue(forKey: old)
                remapped = remapped.filter { $0.key != old && $0.value != old }
            }
        }
    }

    public func queryNodes(query: String) async throws -> ZephyrKit.NodeQueryResult {
        guard let c = await nodes() else {
            if mockData { return try await fallback.queryNodes(query: query) }
            return ZephyrKit.NodeQueryResult(query: query, total: 0, sections: [], highlights: [], tookMicros: 0, token: 0)
        }
        let r = try await run { try c.queryNodes(query: query) }
        rememberQuery(token: r.token, query: query)
        return ZephyrKit.NodeQueryResult(query: r.query, total: Int64(r.total), sections: r.sections.map(CoreEngine.section),
                                         highlights: r.highlights, tookMicros: Int64(r.tookMicros), token: Int64(bitPattern: r.token))
    }

    public func nodeRows(token: Int64, offset: Int64, limit: Int32) async throws -> ZephyrKit.NodePage {
        guard let c = await nodes() else {
            if mockData { return try await fallback.nodeRows(token: token, offset: offset, limit: limit) }
            return ZephyrKit.NodePage(rows: [], offset: offset, total: 0)
        }
        let original = UInt64(bitPattern: token)
        let t = locked { remapped[original] ?? original }
        let off = UInt64(max(0, offset)), lim = UInt32(max(0, min(500, limit)))
        let page: NodePage
        do {
            // MobileCore（UniFFI）内部自带锁，跨队列调用安全；生成类型未标 Sendable。
            nonisolated(unsafe) let core = c
            page = try await withCheckedThrowingContinuation { (k: CheckedContinuation<NodePage, Error>) in
                queue.async { do { k.resume(returning: try core.nodeRows(token: t, offset: off, limit: lim)) } catch { k.resume(throwing: error) } }
            }
        } catch let e as MobileError {
            guard case .StaleToken = e else { throw CoreEngine.map(e) }
            // 订阅更新重建了库：用同一查询换新 token，列表继续翻页（与 Android 一致）。
            guard let q = locked({ queries[original] }) else { throw ZephyrError(code: .internal, message: "stale_token") }
            let fresh = try await run { try c.queryNodes(query: q) }.token
            rememberQuery(token: fresh, query: q, replacing: original)
            page = try await run { try c.nodeRows(token: fresh, offset: off, limit: lim) }
        }
        let ids = page.rows.map(\.id)
        let now = clock()
        let maxAge = latencyFreshMillis   // 与 testedCount / 最快节点同一有效期，测过的节点不会在列表里“消失”
        let lat = await runQuiet { c.cachedLatencies(ids: ids, nowMillis: now, maxAgeMillis: maxAge) }
        let rows = zip(page.rows, lat).map { r, ms -> NodeSummary in var s = CoreEngine.row(r); s.latencyMs = ms.map(CoreEngine.latency); return s }
        return ZephyrKit.NodePage(rows: rows, offset: Int64(page.offset), total: Int64(page.total))
    }

    /// 延迟结果的有效期 = 设置里的“延迟结果保留”（REVIEW-Q2 X-P1-5，此前写死 24 h）。
    var latencyFreshMillis: Int64 { Int64(max(1, loadSettings().latencyTtlHours)) * 3_600_000 }

    public func node(id: NodeId) async throws -> ZephyrKit.NodeDetail {
        guard let c = await nodes() else {
            if mockData { return try await fallback.node(id: id) }
            throw ZephyrError(code: .nodeNotFound, message: String(id, radix: 16))
        }
        let d = try await run(.nodeNotFound) { try c.nodeDetail(id: id) }
        var summary = CoreEngine.row(d.row)
        if let ms = d.latencyMs { summary.latencyMs = CoreEngine.latency(ms) }
        return ZephyrKit.NodeDetail(summary: summary, server: d.server, port: d.port, subscription: d.subscription, extra: d.extra)
    }

    // MARK: §24 解锁检测（CoreEngine+Unlock.swift）

    public func unlockCatalog() async -> [ZephyrKit.UnlockSpec] {
        guard core != nil else { return await fallback.unlockCatalog() }
        return coreUnlockCatalog().map(CoreEngine.unlock)
    }

    public func unlockResults(nodeId: NodeId) async -> [ZephyrKit.UnlockResult] {
        guard let c = core else { return await fallback.unlockResults(nodeId: nodeId) }
        return await runQuiet { c.unlockResults(nodeId: nodeId, maxAgeMillis: 0) }.map(CoreEngine.unlock)
    }

    public func runUnlockCheck(nodeId: NodeId, ids: [String]) async throws -> [ZephyrKit.UnlockResult] {
        guard let c = core else { return try await fallback.runUnlockCheck(nodeId: nodeId, ids: ids) }
        guard let t = tunnel else { throw ZephyrError(code: .notRunning, message: "no tunnel (simulator)") }
        return try await liveUnlockCheck(c, t, nodeId: nodeId, ids: ids)
    }

    /// 契约 §5：分批（≤512）由核心给出代理定义，扩展里 zm_url_test 实测，结果入核心延迟缓存并推给 latencyUpdates。
    /// 隧道未连接时改测 TCP 握手（契约 §14.u，CoreEngine+TcpPing.swift）。
    public func testLatency(ids: [NodeId]) async {
        guard let c = await nodes() else { if mockData { await fallback.testLatency(ids: ids) }; return }
        var seen = Set<NodeId>()
        let unique = ids.filter { seen.insert($0).inserted }
        guard let t = tunnel, await isTunnelConnected(t) else { return await tcpPing(c, ids: unique) }
        for start in stride(from: 0, to: unique.count, by: 512) {
            if Task.isCancelled { return }
            let chunk = Array(unique[start..<min(start + 512, unique.count)])
            guard let json = try? await run(.nodeNotFound, { try c.latencyTestBatch(ids: chunk) }), json != "[]",
                  let out = await t.urlTest(proxiesJSON: json, url: "https://www.gstatic.com/generate_204", timeoutMs: 5000) else { continue }
            let now = clock()
            guard let samples = try? await run(.nodeNotFound, { try c.recordUrlTest(resultJson: out, nowMillis: now) }), !samples.isEmpty else { continue }
            let updates = samples.map { LatencyUpdate(id: $0.id, latencyMs: $0.ms, at: $0.at) }
            for w in locked({ Array(latencyWatchers.values) }) { w.yield(updates) }
        }
    }

    /// 契约 §15.d：scanTargets 选出这一轮该测的节点（≤512，未测优先、再按最旧；有效期内已测的跳过），
    /// 64 个一组走 testLatency（隧道连着用 zm_url_test，否则 TCP 握手），每组回来推一次进度。
    public func scanLatency(query: String) -> AsyncStream<ZephyrKit.ScanProgress> {
        AsyncStream { cont in
            let task = Task { [weak self] in
                defer { cont.finish() }
                guard let self else { return }
                guard let c = await self.nodes() else {
                    if self.mockData { for await p in self.fallback.scanLatency(query: query) { cont.yield(p) } }
                    return
                }
                let now = self.clock()
                let maxAge = self.latencyFreshMillis
                guard let ids = try? await self.run(.nodeNotFound, { try c.scanTargets(query: query, limit: 512, nowMillis: now, maxAgeMillis: maxAge) }),
                      !ids.isEmpty else { return }
                var done = 0
                cont.yield(ZephyrKit.ScanProgress(done: 0, total: ids.count))
                for start in stride(from: 0, to: ids.count, by: 64) {
                    if Task.isCancelled { return }
                    let chunk = Array(ids[start..<min(start + 64, ids.count)])
                    await self.testLatency(ids: chunk)
                    done += chunk.count
                    cont.yield(ZephyrKit.ScanProgress(done: done, total: ids.count))
                }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    public func latencyUpdates() -> AsyncStream<[LatencyUpdate]> {
        guard core != nil else { return fallback.latencyUpdates() }
        let id = UUID()
        let (stream, cont) = AsyncStream<[LatencyUpdate]>.makeStream(bufferingPolicy: .bufferingNewest(8))
        locked { latencyWatchers[id] = cont }
        cont.onTermination = { [weak self] _ in self?.locked { _ = self?.latencyWatchers.removeValue(forKey: id) } }
        return stream
    }

    // MARK: - §6 规则

    public func ruleStats() async -> ZephyrKit.RuleStats {
        guard let c = await rules() else {
            return mockData ? await fallback.ruleStats() : ZephyrKit.RuleStats(total: 0, layers: [], compiled: false, diskBytes: 0)
        }
        let s = await runQuiet { c.ruleStats() }
        return ZephyrKit.RuleStats(
            total: Int64(s.total),
            layers: s.layers.map { ZephyrKit.RuleLayer(index: Int32($0.index), kind: CoreEngine.kind($0.kind), name: $0.name,
                                                       count: Int64($0.count), note: $0.note) },
            compiled: true, diskBytes: Int64(s.diskBytes))
    }

    public func testRule(input: String) async throws -> ZephyrKit.RuleTrace {
        guard let core else { return try await fallback.testRule(input: input) }
        if mockData, await rules() == nil { return try await fallback.testRule(input: input) }
        let c = core
        let t = try await run(.ruleInputInvalid) { try c.testRule(input: input) }
        let scene = (try? await readScenes())?.first { $0.id == t.policy || $0.name.caseInsensitiveCompare(t.policy) == .orderedSame }
        return ZephyrKit.RuleTrace(input: t.input, isIp: t.isIp, layerIndex: t.layerIndex.map { Int32($0) }, rule: t.rule,
                                   ruleNo: t.ruleNo.map { Int64($0) }, policy: t.policy, scene: scene, exitIp: scene?.exitIp,
                                   tookMicros: Int64(t.tookMicros))
    }

    // MARK: - §7 订阅（核心解析/存储；平台只拉取）

    public func subscriptions() -> AsyncStream<[ZephyrKit.Subscription]> {
        guard core != nil else { return mockData ? fallback.subscriptions() : CoreEngine.just([]) }
        let id = UUID()
        let (stream, cont) = AsyncStream<[ZephyrKit.Subscription]>.makeStream(bufferingPolicy: .bufferingNewest(1))
        locked { subsWatchers[id] = cont }
        cont.onTermination = { [weak self] _ in self?.locked { _ = self?.subsWatchers.removeValue(forKey: id) } }
        Task { [weak self] in await self?.publishSubs() }
        return stream
    }

    @discardableResult
    private func publishSubs() async -> [ZephyrKit.Subscription] {
        guard let c = core else { return [] }
        let list = await runQuiet { c.subscriptions() }.map(CoreEngine.sub)
        for w in locked({ Array(subsWatchers.values) }) { w.yield(list) }
        return list
    }

    public func subscriptionsSummary() async -> ZephyrKit.SubscriptionsSummary {
        guard let c = core else {
            return mockData ? await fallback.subscriptionsSummary() : ZephyrKit.SubscriptionsSummary(count: 0, totalNodes: 0)
        }
        let s = await runQuiet { c.subscriptionsSummary() }
        return ZephyrKit.SubscriptionsSummary(count: s.count, totalNodes: s.totalNodes)
    }

    public func importSubscription(source: ImportSource, payload: String) async throws -> ZephyrKit.Subscription {
        guard let c = core else { return try await fallback.importSubscription(source: source, payload: payload) }
        let p = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !p.isEmpty else { throw ZephyrError(code: .subscriptionInvalid, message: "empty") }

        // 二维码 / 剪贴板：交给核心按契约 §15 解析（桌面"同步到手机"码、clash:// 安装链接、裸链接），可能一次多条。
        // 剪贴板粘的是整份 Clash / mihomo 配置时按本地配置导入（§7 file 同一路径）。
        var items: [(name: String?, url: URL?, auto: Int32?)]
        let pastedConfig = source == .clipboard && ParsedImport.looksLikeConfig(p)
        if source == .qr || (source == .clipboard && !pastedConfig) {
            let parsed: [(name: String?, url: String, auto: Int32?)]
            do {
                parsed = try await run(.subscriptionInvalid) {
                    try parseImportPayload(payload: p).items.map { (name: $0.name, url: $0.url, auto: $0.autoUpdateHours) }
                }
            } catch let e as ZephyrError where e.code == .ruleInputInvalid {
                // 核心的 Invalid 默认映射到规则输入错误；导入场景统一报订阅无效（UI 文案“不是订阅链接或导入码”）。
                throw ZephyrError(code: .subscriptionInvalid, message: e.message)
            }
            items = try parsed.map { it in
                guard let u = CoreEngine.httpURL(it.url) else { throw ZephyrError(code: .subscriptionInvalid, message: "not a subscription link") }
                return (name: it.name, url: u, auto: it.auto)
            }
        } else if source == .url {
            guard let url = CoreEngine.httpURL(p) else { throw ZephyrError(code: .subscriptionInvalid, message: "not a subscription link") }
            items = [(name: nil, url: url, auto: nil)]
        } else {
            items = [(name: nil, url: CoreEngine.httpURL(p), auto: nil)]
        }

        // 契约 §15：`item.autoUpdateHours ?? 默认`，默认取设置里的自动更新间隔（E32，与 Android 一致）。
        let defaultHours = loadSettings().autoUpdateHours
        var first: ZephyrKit.Subscription?
        for it in items {
            if Task.isCancelled { break }
            let s = try await importOne(c, url: it.url, body: p, name: it.name, autoUpdateHours: it.auto ?? defaultHours)
            if first == nil { first = s }
        }
        invalidateLibrary()
        await publishSubs()
        await bumpScenes()
        scheduleRuleProviderRefresh()
        // 首个订阅导入后就写出配置：控制中心 / 小组件的连接开关由扩展直接启动隧道，不能等到 App 里点连接（X-P1-6）。
        if let t = tunnel { await reloadTunnelIfRunning(t) }
        guard let first else { throw ZephyrError(code: .cancelled) }
        return first
    }

    /// 拉取（有 url 时）并导入一条。名字：载荷给的 > 响应的文件名 > 脱敏域名。
    private func importOne(_ c: MobileCore, url: URL?, body: String, name: String?,
                           autoUpdateHours: Int32) async throws -> ZephyrKit.Subscription {
        let got: FetchedBody
        if let url { got = try await fetch(url) } else { got = FetchedBody(body: body) }
        let name = name
            ?? got.fileName.map { ($0 as NSString).deletingPathExtension }.flatMap { $0.isEmpty ? nil : $0 }
            ?? CoreEngine.defaultName(url)
        let fetched = FetchedSubscription(body: got.body, userinfo: got.userInfo, nowMillis: clock())
        let urlString = url?.absoluteString
        let s = try await run(.subscriptionInvalid) {
            try c.importSubscription(name: name, url: urlString, fetched: fetched, autoUpdateHours: autoUpdateHours, progress: nil)
        }
        cacheScriptSample(got.body, id: s.id)
        return CoreEngine.sub(s)
    }

    /// 规则集（契约 §14.w）：后台拉取到期的 http 规则集并编译为规则页第 3 层起。返回成功编译的个数。
    /// 真实路由由扩展里的 mihomo 自己拉取；这里只服务规则页计数、testRule 与命令搜索。
    @discardableResult
    public func refreshRuleProviders(force: Bool = false) async -> Int {
        guard let c = core else { return 0 }
        let now = clock()
        let due = await runQuiet { c.ruleProviders(nowMillis: now) }.filter { force || $0.due }
        var ok = 0
        for p in due where p.format != "mrs" {
            if Task.isCancelled { break }
            guard let url = URL(string: p.url), let got = try? await fetch(url) else { continue }
            let at = clock()
            if (try? await run(.ruleInputInvalid, { try c.compileRuleProvider(name: p.name, body: got.body, nowMillis: at) })) != nil { ok += 1 }
        }
        ok += await refreshGeo(c, force: force)
        if ok > 0 { locked { rulesReady = nil } }
        return ok
    }

    /// GEOSITE / GEOIP：下载订阅用到的 dat 到核心给的路径，再由核心抽取分类编译成层（每周到期）。
    private func refreshGeo(_ c: MobileCore, force: Bool) async -> Int {
        var ok = 0
        for s in await runQuiet({ c.geoSources(nowMillis: self.clock()) }) where force || s.due {
            if Task.isCancelled { break }
            guard let url = URL(string: s.url), url.scheme == "https" else { continue }
            let dest = URL(fileURLWithPath: s.path)
            do { try await downloader(url, dest) } catch { continue }
            let at = clock()
            if let n = try? await run(.ruleInputInvalid, { try c.compileGeo(kind: s.kind, nowMillis: at) }) { ok += Int(n) }
        }
        return ok
    }

    /// 下载到临时文件后原子替换，失败不破坏旧文件。
    public static let httpDownload: @Sendable (URL, URL) async throws -> Void = { url, dest in
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 120)
        req.setValue("clash.meta/zephyr-mobile", forHTTPHeaderField: "User-Agent")
        let (tmp, resp) = try await URLSession.shared.download(for: req)
        guard let h = resp as? HTTPURLResponse, (200..<300).contains(h.statusCode) else {
            try? FileManager.default.removeItem(at: tmp)
            throw URLError(.badServerResponse)
        }
        let fm = FileManager.default
        try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        if fm.fileExists(atPath: dest.path) {
            _ = try fm.replaceItemAt(dest, withItemAt: tmp)
        } else {
            try fm.moveItem(at: tmp, to: dest)
        }
    }

    private func scheduleRuleProviderRefresh() {
        Task.detached(priority: .utility) { [weak self] in await self?.refreshRuleProviders() }
    }

    public func previewUpdate(id: String) async throws -> ZephyrKit.SubscriptionDiff {
        guard let c = core else { return try await fallback.previewUpdate(id: id) }
        let got = try await fetchFor(id, c)
        let fetched = FetchedSubscription(body: got.body, userinfo: got.userInfo, nowMillis: clock())
        return CoreEngine.diff(try await run(.subscriptionInvalid) { try c.previewSubscriptionUpdate(id: id, fetched: fetched) })
    }

    public func updateSubscription(id: String) async throws -> ZephyrKit.SubscriptionDiff {
        guard core != nil else { return try await fallback.updateSubscription(id: id) }
        let d = try await applyUpdate(id: id)
        if let t = tunnel { await reloadTunnelAfterUpdates(t, diffs: [d]) }
        return CoreEngine.diff(d)
    }

    /// 全部更新：只在最后重载一次隧道（此前每个订阅各重载一次）；单个失败不影响其余，
    /// 但全部失败时抛出第一个错误，让界面能提示（此前 `try?` 吞掉，显示“已更新 0 个订阅”）。
    public func updateAll() async throws -> [ZephyrKit.SubscriptionDiff] {
        guard let c = core else { return try await fallback.updateAll() }
        let ids = await runQuiet { c.subscriptions() }.filter { $0.url != nil }.map(\.id)
        return try await updateBatch(ids)
    }

    /// 后台自动更新的一批（契约 §29.c：一批最多重载一次）。语义同 `updateAll`，只是范围由调用方给。
    public func updateSubscriptions(ids: [String]) async throws -> [ZephyrKit.SubscriptionDiff] {
        guard core != nil else { return try await fallback.updateSubscriptions(ids: ids) }
        return try await updateBatch(ids)
    }

    private func updateBatch(_ ids: [String]) async throws -> [ZephyrKit.SubscriptionDiff] {
        var out: [SubscriptionDiff] = []
        var firstError: Error?
        for id in ids {
            try Task.checkCancellation()
            do { out.append(try await applyUpdate(id: id)) } catch is CancellationError { throw CancellationError() } catch {
                if firstError == nil { firstError = error }
            }
        }
        if !out.isEmpty, let t = tunnel { await reloadTunnelAfterUpdates(t, diffs: out) }
        if out.isEmpty, let firstError { throw firstError }
        return out.map(CoreEngine.diff)
    }

    /// 契约 v0.16 §29.c：订阅更新后按需重载。生效订阅的生效正文变了（`isActive && contentChanged`），
    /// 或重新生成的运行配置文本与 App Group 里那份不同（兜底：场景注入、规则集等间接变化），才走 `reloadTunnelIfRunning`
    /// （重写配置；已连接热重载、连接中连上后补一次）。都没变就什么都不做——只刷新了用量 / 到期，不打断现有连接。
    /// 断开时同样比较：配置没变就不必重写（控制中心直接起隧道读到的仍是最新配置）。
    func reloadTunnelAfterUpdates(_ t: any TunnelPort, diffs: [SubscriptionDiff]) async {
        if !CoreEngine.updatesNeedReload(diffs) {
            if await effectiveKernel(await currentSettings()) == .singbox {
                // sing-box：每次渲染 secret 都换新，去掉 secret 再比（§27.i ③）；zs_reload 会断开现有连接，能省则省。
                let url = CoreEngine.singboxConfigURL(configURL: t.configURL)
                let current = (try? String(contentsOf: url, encoding: .utf8)).flatMap(CoreEngine.singboxComparable)
                if let current, let fresh = try? await singboxTunnelConfig(home: url.deletingLastPathComponent(),
                                                                           controllerSocket: t.controllerSocketPath,
                                                                           resources: singboxResources),
                   CoreEngine.singboxComparable(fresh.json) == current {
                    return
                }
            } else {
                let current = try? String(contentsOf: t.configURL, encoding: .utf8)
                if let current, let fresh = try? await tunnelConfigText(configURL: t.configURL, controllerSocket: t.controllerSocketPath), fresh == current {
                    return
                }
            }
        }
        await reloadTunnelIfRunning(t)
    }

    /// §29.c 第一条：本批里有生效订阅的内容变了。
    static func updatesNeedReload(_ diffs: [SubscriptionDiff]) -> Bool {
        diffs.contains { $0.isActive && $0.contentChanged }
    }

    /// 取回并应用一个订阅的新内容；不重载隧道（由调用方决定何时重载）。
    private func applyUpdate(id: String) async throws -> SubscriptionDiff {
        guard let c = core else { throw ZephyrError(code: .subscriptionInvalid, message: "no core") }
        let got = try await fetchFor(id, c)
        let fetched = FetchedSubscription(body: got.body, userinfo: got.userInfo, nowMillis: clock())
        let d = try await run(.subscriptionInvalid) { try c.updateSubscription(id: id, fetched: fetched, progress: nil) }
        cacheScriptSample(got.body, id: id)
        invalidateLibrary()
        await publishSubs()
        await bumpScenes()
        scheduleRuleProviderRefresh()
        return d
    }

    public func deleteSubscription(id: String) async throws {
        guard let c = core else { return try await fallback.deleteSubscription(id: id) }
        try await run(.subscriptionInvalid) { try c.deleteSubscription(id: id) }
        try? FileManager.default.removeItem(at: scriptSampleURL(id))
        invalidateLibrary()
        await publishSubs()
        await bumpScenes()
    }

    // MARK: §26 订阅覆写脚本

    // 契约 §27.b / §27.e ①（实现细节见 CoreEngine+Singbox.swift）；fallback 是 private，只能写在本文件。
    public func availableKernels() async -> [ZephyrKit.KernelKind] {
        guard core != nil else { return await fallback.availableKernels() }
        return CoreEngine.kernelChoices(rendererAvailable: isSingboxRendererAvailable, buildHasSingbox: CoreEngine.buildHasSingbox)
    }

    public func kernelUnsupportedNodes() async -> Set<String> {
        guard core != nil else { return await fallback.kernelUnsupportedNodes() }
        return locked { singboxDropped }
    }

    public func overrideScriptSupported() async -> Bool {
        guard core != nil else { return await fallback.overrideScriptSupported() }
        return coreOverrideScriptSupported()
    }

    public func overrideScript(subscriptionId: String) async throws -> String? {
        guard let c = core else { return try await fallback.overrideScript(subscriptionId: subscriptionId) }
        return try await run(.subscriptionNotFound) { try c.overrideScript(subscriptionId: subscriptionId) }
    }

    public func overrideScriptStatus(subscriptionId: String) async -> ZephyrKit.OverrideScriptRun? {
        guard let c = core else { return await fallback.overrideScriptStatus(subscriptionId: subscriptionId) }
        let status: OverrideScriptRun? = await runQuiet { try? c.overrideScriptStatus(subscriptionId: subscriptionId) }
        return status.map(CoreEngine.scriptRun)
    }

    /// 样本 = 该订阅最近一次拉取到的原始正文（导入 / 更新时缓存）；没有缓存时按订阅地址拉一次（本地配置没有地址 → subscription_invalid）。
    public func testOverrideScript(subscriptionId: String, source: String) async throws -> ZephyrKit.OverrideScriptRun {
        guard let c = core else { return try await fallback.testOverrideScript(subscriptionId: subscriptionId, source: source) }
        let sample = try await scriptSample(subscriptionId, c)
        return CoreEngine.scriptRun(try await runScript { try c.testOverrideScript(source: source, sampleYaml: sample) })
    }

    /// 契约 §26.b：设置成功后节点库 / 订阅规则已由核心重建；隧道运行中重写配置并热重载，重载失败 → undoOverrideScript 回滚、
    /// 再按旧配置重写一次，抛 core_crashed（§16.b③）。
    public func setOverrideScript(subscriptionId: String, source: String?) async throws -> ZephyrKit.OverrideScriptRun? {
        guard let c = core else { return try await fallback.setOverrideScript(subscriptionId: subscriptionId, source: source) }
        let result = try await runScript { try c.setOverrideScript(subscriptionId: subscriptionId, source: source) }
        invalidateLibrary()
        await publishSubs()
        await bumpScenes()
        if let t = tunnel {
            do {
                try await reloadTunnelChecked(t)
            } catch {
                appLog(.error, "override script reload failed, undo: \(error)")
                _ = await runQuiet { (try? c.undoOverrideScript(subscriptionId: subscriptionId)) != nil }
                invalidateLibrary()
                await publishSubs()
                await bumpScenes()
                await reloadTunnelIfRunning(t)
                throw ZephyrError(code: .coreCrashed, message: "reload after setOverrideScript: \(error)")
            }
        }
        appLog(.info, source?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true ? "覆写脚本已清除" : "覆写脚本已保存")
        return result.map(CoreEngine.scriptRun)
    }

    /// 同 `reloadTunnelIfRunning`，但已连接时把扩展的重载失败抛出来（覆写脚本要据此回滚）。
    func reloadTunnelChecked(_ t: any TunnelPort) async throws {
        let st = await t.currentStatus()
        try await writeTunnelConfig(to: t.configURL, controllerSocket: t.controllerSocketPath)
        switch st {
        case .connected: try await t.reloadConfig()
        case .connecting: afterConnect(t) { try? await t.reloadConfig() }
        default: break
        }
    }

    /// 脚本相关调用：`Invalid("override_invalid: …")` → override_invalid（§26.e），其余按默认映射（SubscriptionNotFound 等）。
    private func runScript<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        do { return try await run(.subscriptionNotFound, body) } catch let e as ZephyrError {
            throw CoreEngine.scriptError(e)
        }
    }

    static func scriptError(_ e: ZephyrError) -> ZephyrError {
        guard let r = e.message.range(of: "override_invalid:") else { return e }
        var msg = String(e.message[r.lowerBound...])
        if msg.hasSuffix("\")") { msg.removeLast(2) }
        return ZephyrError(code: .overrideInvalid, message: msg)
    }

    func scriptSampleURL(_ id: String) -> URL {
        let safe = id.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? id
        return settingsURL.deletingLastPathComponent().appendingPathComponent("script-samples/\(safe).txt")
    }

    /// 导入 / 更新成功后缓存原始正文，供覆写脚本试运行做样本（契约 §26.b「平台可从拉取缓存」）。失败忽略。
    private func cacheScriptSample(_ body: String, id: String) {
        let url = scriptSampleURL(id)
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? Data(body.utf8).write(to: url, options: .atomic)
    }

    private func scriptSample(_ id: String, _ c: MobileCore) async throws -> String {
        if let cached = try? String(contentsOf: scriptSampleURL(id), encoding: .utf8) { return cached }
        let got = try await fetchFor(id, c)
        cacheScriptSample(got.body, id: id)
        return got.body
    }

    /// 契约 §22.a：设为生效订阅。核心把它移到第一位、落盘并同步第 2 层规则（节点库不重建）；
    /// 顺序确实变了才重写隧道配置、运行中热重载（同订阅更新，失败按 §16.b③ 保持旧配置）。
    public func setActiveSubscription(id: String) async throws -> [ZephyrKit.Subscription] {
        guard let c = core else { return try await fallback.setActiveSubscription(id: id) }
        let before = await runQuiet { c.subscriptions().first?.id }
        let list = try await run(.subscriptionNotFound) { try c.setActiveSubscription(id: id) }.map(CoreEngine.sub)
        guard before != id else { return list }
        appLog(.info, "生效订阅 → \(list.first?.name ?? id)")
        await publishSubs()
        await bumpScenes()
        if let t = tunnel { await reloadTunnelIfRunning(t) }
        return list
    }

    /// 契约 §22.b：首页「错误详情」统一经核心脱敏。
    public func redactDiagnostic(text: String) -> String { coreRedactDiagnostic(text) }

    private func fetchFor(_ id: String, _ c: MobileCore) async throws -> FetchedBody {
        guard let raw = try await run(.subscriptionInvalid, { try c.subscriptionFetchUrl(id: id) }), let url = CoreEngine.httpURL(raw) else {
            throw ZephyrError(code: .subscriptionInvalid, message: "local profile")
        }
        return try await fetch(url)
    }

    private func fetch(_ url: URL) async throws -> FetchedBody {
        do { return try await fetcher(url) } catch let e as ZephyrError { throw e } catch {
            throw ZephyrError(code: .subscriptionFetchFailed, message: error.localizedDescription)
        }
    }

    /// 默认拉取：clash 兼容 UA，读 subscription-userinfo 与 Content-Disposition 文件名。
    public static let httpFetch: @Sendable (URL) async throws -> FetchedBody = { url in
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("clash.meta/zephyr-mobile", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ZephyrError(code: .subscriptionFetchFailed, message: "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard let body = String(data: data, encoding: .utf8) else {
            throw ZephyrError(code: .subscriptionInvalid, message: "not utf-8")
        }
        let disposition = http.value(forHTTPHeaderField: "Content-Disposition")
        return FetchedBody(body: body, userInfo: http.value(forHTTPHeaderField: "subscription-userinfo"),
                           fileName: disposition.flatMap { CoreEngine.contentDispositionFileName($0) })
    }

    static func contentDispositionFileName(_ v: String) -> String? {
        for part in v.split(separator: ";").map({ $0.trimmingCharacters(in: .whitespaces) }) {
            if part.lowercased().hasPrefix("filename*="), let r = part.range(of: "''") {
                return String(part[r.upperBound...]).removingPercentEncoding
            }
            if part.lowercased().hasPrefix("filename=") {
                return String(part.dropFirst("filename=".count)).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
            }
        }
        return nil
    }

    static func httpURL(_ s: String) -> URL? {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", u.host != nil else { return nil }
        return u
    }

    static func defaultName(_ url: URL?) -> String {
        guard let url else { return ZL.tr("本地配置") }
        guard let host = url.host else { return ZL.tr("新订阅") }
        let parts = host.split(separator: ".").map(String.init).filter { !$0.isEmpty }
        let base = parts.count >= 2 ? parts[parts.count - 2] : (parts.first ?? ZL.tr("新订阅"))
        return base.prefix(1).uppercased() + base.dropFirst()
    }

    /// 隧道启动前由 App 调用：当前订阅 + 设置 → mihomo YAML（unix socket 控制口、系统 TUN fd 由扩展填）。
    public func runtimeConfig(subscriptionId: String, options: RuntimeOptions) async throws -> String {
        guard let c = core else { throw ZephyrError(code: .notRunning, message: "core unavailable") }
        return try await run(.subscriptionInvalid) { try c.runtimeConfig(subscriptionId: subscriptionId, options: options) }
    }

    /// iOS 隧道启动前由 App 调用：当前订阅 + 设置 → mihomo YAML，原子写到 `url`（App Group/core/config.yaml）。
    /// tun.file-descriptor 写哨兵 -1，由 PacketTunnel 拿到 utun fd 后替换（扩展不链接 Rust 核心，省 NE 内存）。
    public func writeTunnelConfig(to url: URL, controllerSocket: String) async throws {
        guard let c = core else { throw ZephyrError(code: .notRunning, message: "core unavailable") }
        // §27：选了 sing-box 且本构建可选 → 写 singbox/config.json（附件同目录），标记 core/kernel = singbox，扩展据此走 zs_*。
        let gen = locked { () -> UInt64 in configGeneration &+= 1; return configGeneration }
        let isCurrent: @Sendable () -> Bool = { [weak self] in self?.locked { self?.configGeneration == gen } ?? false }
        let settings = await currentSettings()
        if await effectiveKernel(settings) == .singbox {
            do {
                let cfg = try await writeSingboxTunnelConfig(to: CoreEngine.singboxConfigURL(configURL: url), controllerSocket: controllerSocket,
                                                             resources: singboxResources, shouldCommit: isCurrent)
                guard isCurrent() else { return }
                try CoreEngine.writeKernelMarker(.singbox, configURL: url)
                locked { singboxDropped = Set(cfg.dropped) }
            } catch is StaleConfigWrite {
                return
            }
            return
        }
        if settings?.kernel == .singbox { appLog(.warning, "sing-box is not available in this build, using mihomo") }
        // 配置旁边就是 zm_start 的 home（App Group/core = AppGroup.coreDirectory）：每次写配置（连接前、订阅 / 设置变更后）
        // 先顺手补地理数据（契约 §20），再生成配置——§25.c 按该目录里有没有 GeoSite.dat 决定国内 DNS 分流的写法。
        let kernelHome = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: kernelHome, withIntermediateDirectories: true)
        await seedKernelGeodata(kernelHome: kernelHome)
        let (id, yaml) = try await generateTunnelConfig(c, controllerSocket: controllerSocket, kernelHome: kernelHome)
        guard isCurrent() else { return }
        try Data(yaml.utf8).write(to: url, options: .atomic)
        try CoreEngine.writeKernelMarker(.mihomo, configURL: url)
        locked { singboxDropped = [] }
        // 契约 v0.11 §23.c：隧道 start / reload 都经这里重写配置；订阅里被原样保留的 DNS / hosts / sniffer 键（只有键名）记一行 info，
        // 用户导出日志即可看到。扩展不链接 Rust 核心，所以在 App 侧生成配置时记。查询失败忽略（与 Android CoreEngine.kt 一致）。
        let notes = await runQuiet { (try? c.runtimeConfigNotes(subscriptionId: id)) ?? [] }
        if let line = CoreEngine.runtimeConfigNotesLine(notes) { appLog(.info, line) }
    }

    /// 与 `writeTunnelConfig(to: configURL, …)` 写入的文本相同，但不落盘、不记日志、不补地理数据（§29.c 比较用）。
    func tunnelConfigText(configURL: URL, controllerSocket: String) async throws -> String {
        guard let c = core else { throw ZephyrError(code: .notRunning, message: "core unavailable") }
        return try await generateTunnelConfig(c, controllerSocket: controllerSocket,
                                              kernelHome: configURL.deletingLastPathComponent()).yaml
    }

    /// 当前（第一个）订阅 + 设置 + 当前模式 → 运行配置文本。
    /// `kernelHome`：config.yaml 所在目录，即 zm_start 的 home_dir（iOS 为 AppGroup.coreDirectory，契约 v0.12 §25.f / §25.g）。
    private func generateTunnelConfig(_ c: MobileCore, controllerSocket: String,
                                      kernelHome: URL) async throws -> (id: String, yaml: String) {
        guard let id = await runQuiet({ c.subscriptions() }).first?.id else {
            // 契约 §16 ②（E07）：没有订阅是 subscription_not_found，不是订阅坏了（#1 C 22:01 ③）。
            throw ZephyrError(code: .subscriptionNotFound, message: "no subscription imported yet")
        }
        let s = await currentSettings()
        var modeIterator = connectionState().makeAsyncIterator()
        let mode = await modeIterator.next()?.mode ?? .rule
        let options = CoreEngine.runtimeOptions(settings: s, mode: mode, controllerSocket: controllerSocket,
                                                kernelHome: kernelHome.path, credentialDefaults: credentialDefaults)
        let yaml = try await run(.subscriptionInvalid) { try c.runtimeConfig(subscriptionId: id, options: options) }
        return (id, yaml)
    }

    /// §23.c 日志行；没有保留键时为 nil（不记）。
    static func runtimeConfigNotesLine(_ keys: [String]) -> String? {
        keys.isEmpty ? nil : "runtime config keeps subscription keys: \(keys.joined(separator: ", "))"
    }

    /// 把核心已下载的 geosite.dat / geoip.dat 拷进内核目录里还没有的位置（`MobileCore.seedKernelGeodata`，只拷缺的、临时名 + 改名）。
    /// geoip.metadb / GeoSite.dat 的主来源是扩展里打包的快照（PacketTunnel/BundledGeodata）；这里补上 geodata-mode 才用的 GeoIP.dat，
    /// 并在包里没带时（Debug 拉取失败）用核心为规则页下载的 dat 兜底。失败不影响连接（内核会有界下载或报 `geodata missing:`）。
    @discardableResult
    public func seedKernelGeodata(kernelHome: URL) async -> [String] {
        guard let c = core else { return [] }
        let path = kernelHome.path
        return await runQuiet { (try? c.seedKernelGeodata(kernelHome: path)) ?? [] }
    }

    /// `kernelHome`：mihomo 内核目录（契约 §25.f），核心只用它判断有没有 GeoSite.dat；nil 时回落到后缀策略。
    static func runtimeOptions(settings s: ZephyrKit.Settings?, mode: ZephyrKit.ProxyMode, controllerSocket: String,
                               kernelHome: String? = nil, credentialDefaults: UserDefaults = .standard) -> RuntimeOptions {
        let dns = s?.dns ?? DnsSettings()
        let tun = s?.tun ?? TunSettings()
        let stack: TunStackKind = switch tun.stack { case .system: .system; case .gvisor: .gvisor; case .mixed: .mixed }
        let coreMode: ProxyMode = switch mode { case .rule: .rule; case .global: .global; case .direct: .direct }
        return RuntimeOptions(
            dns: DnsConfig(fakeIp: dns.fakeIp, nameservers: dns.nameservers, fallback: dns.fallback, ipv6: dns.ipv6),
            tun: TunConfig(stack: stack, mtu: tun.mtu, ipv6: tun.ipv6, strictRoute: tun.strictRoute, fileDescriptor: -1),
            mode: coreMode, controllerSocket: controllerSocket, findProcess: false, logLevel: "warning",
            localProxy: localProxy(settings: s, defaults: credentialDefaults), kernelHome: kernelHome,
            webrtcLeakProtection: s?.webrtcLeakProtection ?? false)
    }

    /// 本地代理（契约 §14.z ④）：只绑 127.0.0.1；开鉴权时用本机生成并保存的凭据——
    /// 与设置页 `localProxyCredential()` 展示 / 复制的是同一个（同一存处、同一 key）。
    static func localProxy(settings s: ZephyrKit.Settings?, defaults: UserDefaults = .standard) -> LocalProxy? {
        guard let s, s.localProxyEnabled, (1024...65535).contains(Int(s.localProxyPort)) else { return nil }
        return LocalProxy(port: UInt16(s.localProxyPort), auth: s.localProxyAuth ? storedLocalProxyCredential(defaults: defaults) : nil)
    }

    // MARK: §16.g ① 本地代理凭据（U9）

    public func localProxyCredential() async -> String {
        CoreEngine.storedLocalProxyCredential(defaults: credentialDefaults)
    }

    /// 换新密码；隧道运行中且本地代理开启 + 需要密码时重写配置并热重载（未连接只重写配置，下次连接生效）。
    public func resetLocalProxyCredential() async -> String {
        let v = CoreEngine.resetStoredLocalProxyCredential(defaults: credentialDefaults)
        if let t = tunnel, let s = await currentSettings(), s.localProxyEnabled, s.localProxyAuth {
            await reloadTunnelIfRunning(t)
        }
        return v
    }

    static let credentialKey = "zephyr.localProxyCredential"
    /// 首次生成与重置互斥，避免并发首读各生成一个。
    private static let credentialLock = NSLock()

    /// "zephyr:<24 位>"（`LocalProxyCredential` 格式），首次生成后保存。
    /// 标准 UserDefaults 时存钥匙串（AfterFirstUnlockThisDeviceOnly、不同步 iCloud；REVIEW-Q2：凭据不落 plist），
    /// 并把旧版 UserDefaults 里的值迁移过去；自定义 defaults（单测）或钥匙串不可用时存 defaults。
    /// 不合法的存量值（格式不符）重新生成。
    static func storedLocalProxyCredential(defaults: UserDefaults = .standard) -> String {
        credentialLock.lock(); defer { credentialLock.unlock() }
        let useKeychain = defaults === UserDefaults.standard
        if useKeychain, let v = KeychainStore.read(credentialKey), LocalProxyCredential.isWellFormed(v) { return v }
        if let v = defaults.string(forKey: credentialKey), LocalProxyCredential.isWellFormed(v) {
            if useKeychain, KeychainStore.write(credentialKey, v) { defaults.removeObject(forKey: credentialKey) }
            return v
        }
        return saveCredential(LocalProxyCredential.generate(), defaults: defaults)
    }

    /// 生成并保存一个与当前不同的新凭据。
    static func resetStoredLocalProxyCredential(defaults: UserDefaults = .standard) -> String {
        credentialLock.lock(); defer { credentialLock.unlock() }
        let useKeychain = defaults === UserDefaults.standard
        let old = (useKeychain ? KeychainStore.read(credentialKey) : nil) ?? defaults.string(forKey: credentialKey)
        var v = LocalProxyCredential.generate()
        while v == old { v = LocalProxyCredential.generate() }
        return saveCredential(v, defaults: defaults)
    }

    /// 调用方持有 credentialLock。钥匙串写不进时删掉钥匙串旧值，免得之后读到过期密码，再回落 defaults。
    private static func saveCredential(_ v: String, defaults: UserDefaults) -> String {
        if defaults === UserDefaults.standard {
            if KeychainStore.write(credentialKey, v) { defaults.removeObject(forKey: credentialKey); return v }
            KeychainStore.delete(credentialKey)
        }
        defaults.set(v, forKey: credentialKey)
        return v
    }

    // MARK: - §8 连接、日志、设置、存储

    public func activeConnections() -> AsyncStream<[ZephyrKit.ConnectionInfo]> {
        if let t = tunnel { return liveConnections(t) }
        return fallback.activeConnections()
    }
    public func closeConnection(id: String) async throws {
        if let t = tunnel { return try await liveClose(t, id: id) }
        try await fallback.closeConnection(id: id)
    }
    public func closeAll() async throws {
        if let t = tunnel { return try await liveClose(t, id: nil) }
        try await fallback.closeAll()
    }
    public func logs(minLevel: LogLevel) -> AsyncStream<LogLine> {
        if let t = tunnel { return liveLogs(t, minLevel: minLevel) }
        return mockData ? fallback.logs(minLevel: minLevel) : appLogs(minLevel: minLevel)
    }

    // MARK: App 日志（#1 ③：连接失败原因进日志页）

    /// 记一行 App 自己的日志（日志页与内核日志混排显示）。
    func appLog(_ level: LogLevel, _ message: String) {
        let line = LogLine(at: clock(), level: level, message: message)
        let watchers = locked { () -> [AsyncStream<LogLine>.Continuation] in
            appLogLines.append(line)
            if appLogLines.count > CoreEngine.appLogCapacity { appLogLines.removeFirst(appLogLines.count - CoreEngine.appLogCapacity) }
            return Array(appLogWatchers.values)
        }
        for w in watchers { w.yield(line) }
    }

    /// App 日志：先补发缓冲里 ≥ minLevel 的，再实时推送。
    func appLogs(minLevel: LogLevel) -> AsyncStream<LogLine> {
        let id = UUID()
        let (stream, cont) = AsyncStream<LogLine>.makeStream(bufferingPolicy: .bufferingNewest(CoreEngine.appLogCapacity))
        let (sink, sinkCont) = AsyncStream<LogLine>.makeStream(bufferingPolicy: .bufferingNewest(CoreEngine.appLogCapacity))
        let backlog = locked { () -> [LogLine] in
            appLogWatchers[id] = sinkCont
            return appLogLines
        }
        for l in backlog where l.level >= minLevel { cont.yield(l) }
        let forward = Task { for await l in sink where l.level >= minLevel { cont.yield(l) }; cont.finish() }
        cont.onTermination = { [weak self] _ in
            forward.cancel(); sinkCont.finish()
            self?.locked { _ = self?.appLogWatchers.removeValue(forKey: id) }
        }
        return stream
    }

    /// 失败原因的日志行（与内核日志一样不本地化，便于搜索 / 反馈）："connect failed (core_crashed): geodata missing: …"。
    static func failureLine(_ e: ZephyrError) -> String {
        let m = e.message.trimmingCharacters(in: .whitespacesAndNewlines)
        return m.isEmpty ? "connect failed (\(e.code.rawValue))" : "connect failed (\(e.code.rawValue)): \(m)"
    }
    /// 设置落盘（dataDir/settings.json）。无核心时回落 fallback；首次无文件用 `defaultSettings`。
    public func settings() -> AsyncStream<ZephyrKit.Settings> {
        guard core != nil else { return fallback.settings() }
        let id = UUID()
        let (stream, cont) = AsyncStream<ZephyrKit.Settings>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let current = loadSettings()
        locked { settingsWatchers[id] = cont }
        cont.yield(current)
        cont.onTermination = { [weak self] _ in self?.locked { _ = self?.settingsWatchers.removeValue(forKey: id) } }
        return stream
    }

    public func updateSettings(patch: ZephyrKit.Settings) async throws {
        guard core != nil else { return try await fallback.updateSettings(patch: patch) }
        guard (1...65535).contains(patch.localProxyPort), patch.latencyTtlHours > 0, patch.autoUpdateHours > 0,
              (576...9000).contains(patch.tun.mtu) else {
            throw ZephyrError(code: .internal, message: "invalid settings value")
        }
        let old = loadSettings()
        try persistSettings(patch)
        if old.latencyTtlHours != patch.latencyTtlHours {
            core?.setLatencyTtlHours(hours: UInt32(max(1, patch.latencyTtlHours)))
        }
        // §27.a：换内核 = 重连（不热切换）；否则影响运行配置的字段变了：隧道运行中热重载。
        if let t = tunnel, old.kernel != patch.kernel {
            let before = await t.currentStatus()
            do {
                try await reconnectForKernelChange(t)
            } catch {
                // 换不过去（如 kernel_unsupported）：设置退回原内核，配置写回原内核；原来连着而现在断了就用原内核重连。
                // 错误交给调用方（设置页横幅 + 回滚）。
                var back = patch
                back.kernel = old.kernel
                try? persistSettings(back)
                try? await writeTunnelConfig(to: t.configURL, controllerSocket: t.controllerSocketPath)
                if before == .connected || before == .connecting, await t.currentStatus() == .disconnected {
                    try? await liveConnect(t)
                }
                throw error
            }
        } else if let t = tunnel, CoreEngine.affectsRuntime(old, patch) {
            await reloadTunnelIfRunning(t)
        }
        if let t = tunnel, old.onDemand != patch.onDemand || old.trustedWifi != patch.trustedWifi
            || old.disconnectOnTrusted != patch.disconnectOnTrusted {
            await t.applyOnDemand(onDemand: patch.onDemand, trustedNetworks: patch.trustedWifi,
                                  disconnectOnTrusted: patch.disconnectOnTrusted, create: false)
        }
    }

    /// 落盘并推给 settings() 的订阅方。
    func persistSettings(_ s: ZephyrKit.Settings) throws {
        do {
            try FileManager.default.createDirectory(at: settingsURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try SharedJSON.encoder.encode(s).write(to: settingsURL, options: .atomic)
        } catch {
            throw ZephyrError(code: .storageFull, message: "\(error)")
        }
        let watchers = locked { () -> [AsyncStream<ZephyrKit.Settings>.Continuation] in
            cachedSettings = s
            return Array(settingsWatchers.values)
        }
        for w in watchers { w.yield(s) }
    }

    static func affectsRuntime(_ a: ZephyrKit.Settings, _ b: ZephyrKit.Settings) -> Bool {
        a.dns != b.dns || a.tun != b.tun || a.localProxyEnabled != b.localProxyEnabled
            || a.localProxyPort != b.localProxyPort || a.localProxyAuth != b.localProxyAuth
            || a.webrtcLeakProtection != b.webrtcLeakProtection   // §28.d：热重载（同 dns）
    }

    func currentSettings() async -> ZephyrKit.Settings? {
        guard core != nil else {
            var it = fallback.settings().makeAsyncIterator()
            return await it.next()
        }
        return loadSettings()
    }

    func loadSettings() -> ZephyrKit.Settings {
        if let s = locked({ cachedSettings }) { return s }
        let s = (try? Data(contentsOf: settingsURL)).flatMap { try? SharedJSON.decoder.decode(ZephyrKit.Settings.self, from: $0) }
            ?? CoreEngine.defaultSettings
        locked { cachedSettings = s }
        return s
    }

    /// 首次安装的设置：本地代理关、不信任任何 Wi-Fi、仅 Wi-Fi 下自动测速与更新。
    public static let defaultSettings = ZephyrKit.Settings(
        onDemand: false, trustedWifi: [], disconnectOnTrusted: false, localProxyPort: 7890, localProxyAuth: true,
        testOnWifiOnly: true, latencyTtlHours: 24, autoUpdateHours: 12, updateOnWifiOnly: true, showChangesBeforeUpdate: true,
        dns: DnsSettings(), tun: TunSettings(), accent: .blue, appearance: .system, shareAnonymousPattern: false,
        localProxyEnabled: false)

    public func storage() async -> ZephyrKit.StorageInfo {
        guard let c = core else { return await fallback.storage() }
        let s = await runQuiet { c.storageInfo() }
        let free = (try? FileManager.default.attributesOfFileSystem(forPath: CoreEngine.defaultDataDir().path)[.systemFreeSize] as? NSNumber)?.int64Value ?? 0
        return ZephyrKit.StorageInfo(nodesBytes: s.nodesBytes, rulesBytes: s.rulesBytes, freeBytes: free)
    }

    // MARK: - §9 命令搜索

    public func commandSuggestions(input: String) async -> [CommandSuggestion] {
        guard await nodes() != nil else { return mockData ? await fallback.commandSuggestions(input: input) : [] }
        return await liveCommandSuggestions(input: input)
    }

    /// 结果集里有效期（设置“延迟结果保留”）内最快的节点（带延迟）；没有测速数据为 nil。
    func fastest(query: String) async -> NodeSummary? {
        guard let c = core else { return nil }
        let now = clock()
        let fresh = latencyFreshMillis
        let top = await runQuiet { (try? c.fastestNodes(query: query, limit: 1, nowMillis: now, maxAgeMillis: fresh)) ?? [] }
        guard let r = top.first, r.latencyMs >= 0 else { return nil }
        var s = CoreEngine.row(r.row)
        s.latencyMs = r.latencyMs
        return s
    }

    // MARK: - 映射

    static func just<T: Sendable>(_ v: T) -> AsyncStream<T> { AsyncStream { $0.yield(v); $0.finish() } }

    static let regionNames: [String: String] = Dictionary(uniqueKeysWithValues: MockNodes.regions.map { ($0.code, $0.name) })

    static func section(_ s: RegionSection) -> ZephyrKit.RegionSection {
        ZephyrKit.RegionSection(region: s.region, name: regionNames[s.region] ?? s.region, count: Int64(s.count), rowOffset: Int64(s.rowOffset))
    }

    static func row(_ r: NodeRow) -> NodeSummary {
        NodeSummary(id: r.id, name: r.name, region: r.region, city: r.city, carrier: r.carrier, tag: r.tag,
                    protocol: r.protocol, multiplier: r.multiplier, uhd: r.uhd)
    }

    static func exitChange(_ x: ExitChange) -> ZephyrKit.ExitChange {
        ZephyrKit.ExitChange(sceneId: x.sceneId, fromRegion: x.fromRegion ?? "", fromIp: x.fromIp, toRegion: x.toRegion,
                             toIp: x.toIp, affectedApps: x.affectedApps, unchangedApps: x.unchangedApps)
    }

    static func filter(_ f: ZephyrKit.SceneNodeFilter) -> SceneNodeFilter {
        switch f { case .uhd: return .uhd }
    }

    static func kitFilter(_ f: SceneNodeFilter) -> ZephyrKit.SceneNodeFilter {
        switch f { case .uhd: return .uhd }
    }

    static func kind(_ k: LayerKind) -> ZephyrKit.LayerKind {
        switch k { case .override: .override; case .subscription: .subscription; case .domain: .domain; case .ip: .ip }
    }

    static func diff(_ d: SubscriptionDiff) -> ZephyrKit.SubscriptionDiff {
        ZephyrKit.SubscriptionDiff(addedNodes: d.addedNodes, removedNodes: d.removedNodes, ruleChanges: d.ruleChanges,
                                   overridesKept: d.overridesKept, scenesRetested: d.scenesRetested)
    }

    static func scriptRun(_ r: OverrideScriptRun) -> ZephyrKit.OverrideScriptRun {
        ZephyrKit.OverrideScriptRun(ok: r.ok, error: r.error.map(scriptErrorKind), message: r.message,
                                    logs: r.logs.map { ZephyrKit.OverrideScriptLog(level: $0.level, message: $0.message) },
                                    ignoredKeys: r.ignoredKeys, durationMs: r.durationMs, nodeCount: r.nodeCount,
                                    diff: r.diff.map(diff), outputYaml: r.outputYaml)
    }

    static func scriptErrorKind(_ k: OverrideScriptErrorKind) -> ZephyrKit.OverrideScriptErrorKind {
        switch k {
        case .syntax: .syntax
        case .runtime: .runtime
        case .timeout: .timeout
        case .memory: .memory
        case .badReturn: .badReturn
        case .rejected: .rejected
        case .tooLarge: .tooLarge
        case .invalidOutput: .invalidOutput
        case .unsupported: .unsupported
        }
    }

    static func sub(_ s: Subscription) -> ZephyrKit.Subscription {
        ZephyrKit.Subscription(id: s.id, name: s.name, url: s.url, nodeCount: s.nodeCount, usedBytes: s.usedBytes,
                               totalBytes: s.totalBytes, remainingBytes: s.remainingBytes, expiresAt: s.expiresAt,
                               updatedAt: s.updatedAt, autoUpdateHours: s.autoUpdateHours, lastDiff: s.lastDiff.map(diff))
    }

    /// 延迟映射（契约 §0 第 4 条 / §18.b，#1 A 2026-11-22 20:43 决定，三端同规则）：核心给的 ms < 0 → -1（超时，state.timeout），
    /// ms ≥ 0 → 原值（0 ms 合法）；只有核心给 nil（无样本 / 过期）才是未测。此前 `> 0` 把超时吞成未测、把 0 ms 算成未测。
    static func latency(_ ms: Int32) -> Int32 { ms < 0 ? -1 : ms }

    static let unselected = NodeSummary(id: NodeId.max, name: "未选择", region: "", protocol: "")

    static func scene(_ s: Scene) -> ZephyrKit.Scene {
        let kind: ZephyrKit.SceneKind = switch s.kind { case .ai: .ai; case .video: .video; case .other: .other; case .custom: .custom }
        let source: ZephyrKit.SceneSource = switch s.source { case .auto: .auto; case .manual: .manual; case .subscriptionGroup: .subscriptionGroup }
        var selected = s.selected.map(row) ?? unselected
        if let ms = s.selectedLatencyMs { selected.latencyMs = latency(ms) }
        return ZephyrKit.Scene(id: s.id, kind: kind, name: s.name, available: s.available, selected: selected, exitIp: s.exitIp,
                               source: source, testedAt: s.testedAt, note: s.note,
                               exceptions: s.exceptions.compactMap { e in e.node.map { ZephyrKit.SceneException(app: e.app, node: row($0), appId: e.appId) } },
                               services: s.services.map { ZephyrKit.ServiceHealth(appId: $0.appId, name: $0.name, ok: $0.ok, checkedAt: $0.checkedAt) },
                               scanQuery: s.scanQuery, nodeFilter: s.nodeFilter.map(kitFilter))
    }
}

/// 设置文件的 JSON 编解码（键名用模型自带的 snake_case CodingKeys）。
enum SharedJSON {
    static let encoder: JSONEncoder = { let e = JSONEncoder(); e.outputFormatting = [.sortedKeys]; return e }()
    static let decoder = JSONDecoder()
}

/// 小型加锁盒子：在 @Sendable 闭包间共享最新值。
final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ v: T) { value = v }
    func get() -> T { lock.lock(); defer { lock.unlock() }; return value }
    func set(_ v: T) { lock.lock(); value = v; lock.unlock() }
}

/// 文件作用域转发：CoreEngine 自己也有 `overrideScriptSupported()`，在类里直接写会解析成方法自身。
private func coreOverrideScriptSupported() -> Bool { overrideScriptSupported() }

/// 文件作用域转发：CoreEngine 自己也有 `redactDiagnostic(text:)`，在类里直接写会解析成方法自身。
private func coreRedactDiagnostic(_ text: String) -> String { redactDiagnostic(text: text) }
