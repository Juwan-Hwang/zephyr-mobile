// CoreEngine 实时部分：经 TunnelPort 的连接 / 模式 / 流量；控制口不可达时给空而不抛。
// 用假的 TunnelPort，不需要 NetworkExtension；MihomoClient 指向不存在的 socket。

import XCTest
import Network
import ZephyrKit

final class FakeTunnel: TunnelPort, @unchecked Sendable {
    let lock = NSLock()
    var started = 0, stopped = 0, reloads = 0
    var mode: ZephyrKit.ProxyMode = .rule
    var status: ConnectionStatus = .disconnected
    let configURL: URL
    let controllerSocketPath: String

    init(dir: URL) {
        configURL = dir.appendingPathComponent("tunnel/config.yaml")
        controllerSocketPath = dir.appendingPathComponent("none.sock").path
        let network = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        networkStream = network.stream
        networkChange = network.continuation
    }

    /// §16.a③：扩展发来的“底层网络变了”。
    let networkStream: AsyncStream<Void>
    let networkChange: AsyncStream<Void>.Continuation
    var statusChecks = 0
    func networkChanges() -> AsyncStream<Void> { networkStream }
    func currentStatus() async -> ConnectionStatus { lock.withLock { statusChecks += 1; return status } }

    func states() -> AsyncStream<ConnectionState> {
        let s = lock.withLock { ConnectionState(status: status, mode: mode) }
        return AsyncStream { $0.yield(s); $0.finish() }
    }
    func start() async throws { lock.withLock { started += 1; status = .connected } }
    func stop() async throws { lock.withLock { stopped += 1; status = .disconnected } }
    func setMode(_ m: ZephyrKit.ProxyMode) async throws { lock.withLock { mode = m } }
    func rate() async -> (up: Int64, down: Int64)? { lock.withLock { status == .connected ? (10, 2048) : nil } }
    /// true = 扩展热重载失败（覆写脚本回滚用例）。
    var failReload = false
    func reloadConfig() async throws {
        let fail = lock.withLock { () -> Bool in reloads += 1; return failReload }
        if fail { throw ZephyrError(code: .coreCrashed, message: "reload failed (test)") }
    }
    struct OnDemandCall: Equatable { var onDemand: Bool, trusted: [String], disconnectOnTrusted: Bool, create: Bool }
    var onDemandCalls: [OnDemandCall] = []
    func applyOnDemand(onDemand: Bool, trustedNetworks: [String], disconnectOnTrusted: Bool, create: Bool) async {
        lock.withLock { onDemandCalls.append(OnDemandCall(onDemand: onDemand, trusted: trustedNetworks, disconnectOnTrusted: disconnectOnTrusted, create: create)) }
    }
    func usageToday() async -> (hourly: [Int64], onlineMillis: Int64)? {
        var h = Array(repeating: Int64(0), count: 24); h[9] = 1_000; h[10] = 500
        return (h, 7_200_000)
    }
    var logCalls = 0
    func logs(since: Int64, minLevel: String, limit: Int32) async -> String? {
        lock.withLock { logCalls += 1 }
        return since == 0 ? #"{"seq":2,"lines":[{"seq":1,"level":"warning","msg":"dial timeout","at":5},{"seq":2,"level":"error","msg":"x","at":6}]}"# : #"{"seq":2,"lines":[]}"#
    }
    /// §24.d：probeOpen 的回复（nil = 扩展不支持 / 未连接）与收到的定义、关闭过的 id。
    var probeReply: String? = #"{"id":"p1","port":1,"user":"u","pass":"p w"}"#
    var probeDefs: [String] = []
    var probeClosed: [String] = []
    func probeOpen(definitionJSON: String) async -> String? {
        lock.withLock { probeDefs.append(definitionJSON); return status == .connected ? probeReply : nil }
    }
    func probeClose(id: String) async { lock.withLock { probeClosed.append(id) } }
    var urlTestInputs: [String] = []
    func urlTest(proxiesJSON: String, url: String, timeoutMs: Int32) async -> String? {
        let connected = lock.withLock { () -> Bool in urlTestInputs.append(proxiesJSON); return status == .connected }
        guard connected, let data = proxiesJSON.data(using: .utf8),
              let defs = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return nil }
        // 假结果：每个 37 ms
        let results = defs.compactMap { $0["name"] as? String }.map { #"{"name":"\#($0)","ms":37}"# }
        return #"{"results":["# + results.joined(separator: ",") + "]}"
    }
}

/// 测试里可变的拉取正文。
final class BodyBox: @unchecked Sendable {
    private let lock = NSLock()
    private var v: String
    init(_ v: String) { self.v = v }
    var value: String {
        get { lock.withLock { v } }
        set { lock.withLock { v = newValue } }
    }
}

final class CoreEngineLiveTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("live-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func make() -> (CoreEngine, FakeTunnel) {
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: CoreEngineTests.yaml, fileName: "Demo.yaml")
        }, tunnel: t)
        return (e, t)
    }

    func testConnectWritesConfigThenStartsTunnel() async throws {
        let (e, t) = make()
        do { try await e.connect(); XCTFail("无订阅不能连接") } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .subscriptionNotFound)
        }
        XCTAssertEqual(t.started, 0)
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        XCTAssertEqual(t.started, 1)
        let yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("file-descriptor: -1"))
        XCTAssertTrue(yaml.contains(t.controllerSocketPath))
        var it = e.connectionState().makeAsyncIterator()
        let st = await it.next()
        XCTAssertEqual(st?.status, .connected)
        try await e.disconnect()
        XCTAssertEqual(t.stopped, 1)
    }

    func testModeGoesToTunnel() async throws {
        let (e, t) = make()
        try await e.setMode(mode: .global)
        XCTAssertEqual(t.mode, .global)
    }

    func testTrafficFromTunnelAndRecentBuffer() async throws {
        let (e, _) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        var it = e.traffic().makeAsyncIterator()
        let s = await it.next()
        XCTAssertEqual(s?.downBps, 2048)
        XCTAssertEqual(s?.upBps, 10)
        XCTAssertEqual(e.recentTraffic(seconds: 60).count, 1)
    }

    func testUnreachableControllerYieldsEmpty() async throws {
        let (e, _) = make()
        var groups = e.policyGroups().makeAsyncIterator()
        let g = await groups.next()
        XCTAssertEqual(g, [])
        var conns = e.activeConnections().makeAsyncIterator()
        let c = await conns.next()
        XCTAssertEqual(c, [])
        do { _ = try await e.groupMembers(group: "Proxy", offset: 0, limit: 10); XCTFail("控制口不可达应抛") } catch {}
    }

    /// 契约 v0.16 §29：更新后只在配置真的变了时重载。正文没变（只有用量头变）→ 不重载；正文变了 → 重载一次；未连接从不重载。
    func testSubscriptionUpdateReloadsOnlyWhenContentChanged() async throws {
        let body = BodyBox(CoreEngineTests.yaml)
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: body.value, userInfo: "upload=\(Int.random(in: 1...999)); download=1; total=10000", fileName: "Demo.yaml")
        }, tunnel: t)
        let sub = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        _ = try await e.updateSubscription(id: sub.id)
        XCTAssertEqual(t.lock.withLock { t.reloads }, 0, "未连接不重载")
        try await e.connect()
        let before = try String(contentsOf: t.configURL, encoding: .utf8)

        _ = try await e.updateSubscription(id: sub.id)
        XCTAssertEqual(t.lock.withLock { t.reloads }, 0, "正文没变：跳过重载")
        XCTAssertEqual(try String(contentsOf: t.configURL, encoding: .utf8), before)

        body.value = CoreEngineTests.yaml.replacingOccurrences(of: "hk2.example", with: "hk2b.example")
        _ = try await e.updateSubscription(id: sub.id)
        XCTAssertEqual(t.lock.withLock { t.reloads }, 1, "生效订阅正文变了：重载一次")
        XCTAssertTrue(try String(contentsOf: t.configURL, encoding: .utf8).contains("hk2b.example"))

        _ = try await e.updateSubscription(id: sub.id)
        XCTAssertEqual(t.lock.withLock { t.reloads }, 1, "再更新一次（未变）不重载")
    }

    /// §29.c：一批更新（全部更新 / 后台到期）最多重载一次；只有非生效订阅变了、运行配置文本不变 → 不重载。
    func testBatchUpdateReloadsAtMostOnce() async throws {
        let bodies = BodyBox("")
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { url in
            let h = url.host?.split(separator: ".").first.map(String.init) ?? "x"
            return CoreEngine.FetchedBody(body: """
            proxies:
              - {name: "\(h)-node", server: \(h)-srv\(bodies.value).example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000001}
            rules:
              - MATCH,DIRECT
            """, fileName: "\(h).yaml")
        }, tunnel: t)
        let alpha = try await e.importSubscription(source: .url, payload: "https://alpha.example.net/sub")
        let beta = try await e.importSubscription(source: .url, payload: "https://beta.example.net/sub")
        try await e.connect()

        let same = try await e.updateAll()
        XCTAssertEqual(same.count, 2)
        XCTAssertEqual(t.lock.withLock { t.reloads }, 0, "都没变：不重载")

        bodies.value = "-v2"
        let configBefore = try String(contentsOf: t.configURL, encoding: .utf8)
        _ = try await e.updateSubscriptions(ids: [beta.id])
        // 只有非生效订阅变了：运行配置文本没变就不重载（场景若引用了它的节点，文本会变，那时重载一次也对）
        let fresh = try await e.tunnelConfigText(configURL: t.configURL, controllerSocket: t.controllerSocketPath)
        let r1 = t.lock.withLock { t.reloads }
        XCTAssertEqual(r1, fresh == configBefore ? 0 : 1)

        bodies.value = "-v3"
        _ = try await e.updateSubscriptions(ids: [alpha.id, beta.id])
        XCTAssertEqual(t.lock.withLock { t.reloads }, r1 + 1, "生效订阅变了：整批只重载一次")
        XCTAssertTrue(try String(contentsOf: t.configURL, encoding: .utf8).contains("alpha-srv-v3"))
    }

    func testUpdatesNeedReloadGate() {
        func d(_ changed: Bool, _ active: Bool) -> SubscriptionDiff {
            SubscriptionDiff(addedNodes: 0, removedNodes: 0, ruleChanges: 0, overridesKept: true, scenesRetested: false,
                             contentChanged: changed, isActive: active)
        }
        XCTAssertFalse(CoreEngine.updatesNeedReload([]))
        XCTAssertFalse(CoreEngine.updatesNeedReload([d(true, false), d(false, true)]))
        XCTAssertTrue(CoreEngine.updatesNeedReload([d(false, false), d(true, true)]))
    }

    /// 契约 §22.a：两个订阅（不同 YAML）时点选第二个——已连接：配置换成它并热重载一次；再点它不重载；
    /// 未连接：只重写配置不重载；不存在 → subscription_not_found。
    func testSetActiveSubscriptionRewritesConfigAndReloads() async throws {
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { url in
            let h = url.host?.split(separator: ".").first.map(String.init) ?? "x"
            return CoreEngine.FetchedBody(body: """
            proxies:
              - {name: "\(h)-node", server: \(h)-srv.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000001}
            rules:
              - DOMAIN-SUFFIX,\(h).test,DIRECT
              - MATCH,DIRECT
            """, fileName: "\(h).yaml")
        }, tunnel: t)
        let alpha = try await e.importSubscription(source: .url, payload: "https://alpha.example.net/sub")
        let beta = try await e.importSubscription(source: .url, payload: "https://beta.example.net/sub")
        try await e.connect()
        XCTAssertTrue(try String(contentsOf: t.configURL, encoding: .utf8).contains("alpha-srv"), "连接用列表第一个")
        let reloads0 = t.lock.withLock { t.reloads }

        let list = try await e.setActiveSubscription(id: beta.id)
        XCTAssertEqual(list.map(\.id), [beta.id, alpha.id])
        let yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("beta-srv") && !yaml.contains("alpha-srv"), yaml)
        XCTAssertEqual(t.lock.withLock { t.reloads }, reloads0 + 1, "运行中热重载一次")
        var subs = e.subscriptions().makeAsyncIterator()
        let streamed = await subs.next()
        XCTAssertEqual(streamed?.map(\.id), [beta.id, alpha.id])

        _ = try await e.setActiveSubscription(id: beta.id)
        XCTAssertEqual(t.lock.withLock { t.reloads }, reloads0 + 1, "已是当前订阅不重载")

        try await e.disconnect()
        _ = try await e.setActiveSubscription(id: alpha.id)
        XCTAssertTrue(try String(contentsOf: t.configURL, encoding: .utf8).contains("alpha-srv"), "断开时也重写配置")
        XCTAssertEqual(t.lock.withLock { t.reloads }, reloads0 + 1, "未连接不重载")

        do { _ = try await e.setActiveSubscription(id: "nope"); XCTFail("应抛") } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .subscriptionNotFound)
        }
    }

    /// 契约 §22.b：错误详情经核心 redactDiagnostic——URL 里的 token / 凭据去掉、空白折叠、超长截断。
    func testRedactDiagnosticUsesCore() {
        let (e, _) = make()
        let r = e.redactDiagnostic(text: "fetch  failed:\n https://user:pw@sub.example.com/api/subscribe?token=SECRET （超时）")
        XCTAssertFalse(r.contains("SECRET") || r.contains("pw@") || r.contains("subscribe"), r)
        XCTAssertTrue(r.hasPrefix("fetch failed: https://"), r)
        XCTAssertEqual(e.redactDiagnostic(text: "geodata missing: GeoSite.dat"), "geodata missing: GeoSite.dat")
        let long = e.redactDiagnostic(text: String(repeating: "错", count: 300))
        XCTAssertEqual(long.count, 241)
        XCTAssertTrue(long.hasSuffix("…"))
    }

    /// REVIEW-Q2 X-P1-6：控制中心 / 小组件由扩展进程直接启动隧道，断开时的配置变更也要落盘，但不重载。
    func testConfigChangeWhileDisconnectedWritesConfigWithoutReload() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        XCTAssertEqual(t.reloads, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: t.configURL.path), "断开时导入订阅也应写出配置")
        try? FileManager.default.removeItem(at: t.configURL)
        try await e.overrideHost(host: "corp.example.com", target: .direct, sceneId: nil, persistent: true)
        let yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("corp.example.com,DIRECT"), yaml)
        XCTAssertEqual(t.reloads, 0, "未连接不重载")
    }

    func testOverrideHostReloadsRunningTunnelAndLandsInConfig() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        try await e.overrideHost(host: "corp.example.com", target: .direct, sceneId: nil, persistent: true)
        XCTAssertEqual(t.reloads, 1)
        let yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("corp.example.com,DIRECT"), yaml)
        try await e.overrideHost(host: "corp.example.com", target: .unchanged, sceneId: nil, persistent: true)
        XCTAssertFalse(try String(contentsOf: t.configURL, encoding: .utf8).contains("corp.example.com"))
    }

    func testSetSceneSourceRecordsSource() async throws {
        let (e, _) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.setSceneSource(sceneId: "video", source: .manual)
        var it = e.scenes().makeAsyncIterator()
        let v = await it.next()?.first { $0.id == "video" }
        XCTAssertEqual(v?.source, .manual)
        XCTAssertEqual(v?.services, [])
    }

    func testRetestWithoutTunnelReturnsCache() async throws {
        let (e, _) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let s = try await e.retestScene(sceneId: "ai")
        XCTAssertEqual(s.id, "ai")
        XCTAssertNil(s.testedAt, "隧道没在跑不探测")
    }

    func testLocalProxyOptions() throws {
        let d = UserDefaults(suiteName: "lp-\(UUID().uuidString)")!
        var s = ZephyrKit.Settings(onDemand: true, trustedWifi: [], disconnectOnTrusted: false, localProxyPort: 7890,
                                   localProxyAuth: false, testOnWifiOnly: true, latencyTtlHours: 24, autoUpdateHours: 12,
                                   updateOnWifiOnly: true, showChangesBeforeUpdate: true, dns: DnsSettings(), tun: TunSettings(),
                                   accent: .blue, appearance: .system, shareAnonymousPattern: true)
        XCTAssertNil(CoreEngine.localProxy(settings: s, defaults: d), "默认关")
        s.localProxyEnabled = true
        s.localProxyPort = 7890
        s.localProxyAuth = true
        let lp = try XCTUnwrap(CoreEngine.localProxy(settings: s, defaults: d))
        XCTAssertEqual(lp.port, 7890)
        XCTAssertEqual(lp.auth, CoreEngine.storedLocalProxyCredential(defaults: d), "凭据稳定")
        XCTAssertTrue(LocalProxyCredential.isWellFormed(lp.auth!), lp.auth!)
        s.localProxyAuth = false
        XCTAssertNil(CoreEngine.localProxy(settings: s, defaults: d)?.auth)
        s.localProxyPort = 80
        XCTAssertNil(CoreEngine.localProxy(settings: s, defaults: d), "特权端口拒绝")
    }

    /// §16.g ①：引擎接口读到的凭据就是写进隧道配置的那个；重置后运行中热重载、配置换成新密码。
    func testLocalProxyCredentialMatchesTunnelConfigAndResetReloads() async throws {
        let d = UserDefaults(suiteName: "lpc-\(UUID().uuidString)")!
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: CoreEngineTests.yaml, fileName: "Demo.yaml")
        }, tunnel: t, credentialDefaults: d)
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let c1 = await e.localProxyCredential()
        XCTAssertTrue(LocalProxyCredential.isWellFormed(c1), c1)
        let again = await e.localProxyCredential()
        XCTAssertEqual(again, c1, "稳定")
        XCTAssertEqual(d.string(forKey: CoreEngine.credentialKey), c1, "自定义 defaults 不碰钥匙串")

        // 未开本地代理：重置不触发重载
        try await e.connect()
        let base = t.reloads
        let c2 = await e.resetLocalProxyCredential()
        XCTAssertNotEqual(c2, c1)
        XCTAssertTrue(LocalProxyCredential.isWellFormed(c2), c2)
        XCTAssertEqual(t.reloads, base, "本地代理关闭时不重载")

        var it = e.settings().makeAsyncIterator()
        let first = await it.next()
        var s = try XCTUnwrap(first)
        s.localProxyEnabled = true
        s.localProxyAuth = true
        try await e.updateSettings(patch: s)
        let yaml1 = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml1.contains(LocalProxyCredential.password(of: c2)), "隧道配置用同一凭据")
        let afterEnable = t.reloads
        let c3 = await e.resetLocalProxyCredential()
        XCTAssertEqual(t.reloads, afterEnable + 1, "运行中 + 需要密码：热重载")
        let yaml2 = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml2.contains(LocalProxyCredential.password(of: c3)))
        XCTAssertFalse(yaml2.contains(LocalProxyCredential.password(of: c2)), "旧密码不再有效")

        // 不需要密码：重置不重载
        s.localProxyAuth = false
        try await e.updateSettings(patch: s)
        let afterNoAuth = t.reloads
        _ = await e.resetLocalProxyCredential()
        XCTAssertEqual(t.reloads, afterNoAuth)
    }

    func testStoredCredentialRegeneratesMalformed() {
        let d = UserDefaults(suiteName: "lpm-\(UUID().uuidString)")!
        d.set("zephyr:short", forKey: CoreEngine.credentialKey)
        let v = CoreEngine.storedLocalProxyCredential(defaults: d)
        XCTAssertTrue(LocalProxyCredential.isWellFormed(v), v)
        XCTAssertEqual(CoreEngine.storedLocalProxyCredential(defaults: d), v)
    }

    func testLatencyViaTunnelRecordsAndStreams() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let q = try await e.queryNodes(query: "")
        let page = try await e.nodeRows(token: q.token, offset: 0, limit: 10)
        let ids = page.rows.map(\.id)
        XCTAssertFalse(ids.isEmpty)
        await e.testLatency(ids: ids)
        XCTAssertTrue(t.urlTestInputs.isEmpty, "未连接不走扩展（改测 TCP 握手）")
        try await e.connect()
        var it = e.latencyUpdates().makeAsyncIterator()
        await e.testLatency(ids: ids + ids)
        XCTAssertEqual(t.urlTestInputs.count, 1, "去重后一批")
        let ups = await it.next()
        XCTAssertEqual(Set(ups?.map(\.id) ?? []), Set(ids))
        XCTAssertEqual(ups?.first?.latencyMs, 37)
        let idx = await e.nodeIndex()
        XCTAssertEqual(idx.testedCount, Int64(ids.count))
        let d = try await e.node(id: ids[0])
        XCTAssertEqual(d.summary.id, ids[0])
        XCTAssertEqual(d.summary.latencyMs, 37)
        XCTAssertTrue(d.server.contains("*"), d.server)
        XCTAssertFalse(t.urlTestInputs[0].isEmpty)
    }

    func testNodeDetailUnknownThrows() async throws {
        let (e, _) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        do { _ = try await e.node(id: 0xdead); XCTFail("应抛 nodeNotFound") } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .nodeNotFound)
        }
    }

    func testSettingsPersistAndReloadOnRuntimeChange() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        var it = e.settings().makeAsyncIterator()
        let first = await it.next()
        var s = try XCTUnwrap(first)
        XCTAssertEqual(s, CoreEngine.defaultSettings)
        try await e.connect()
        s.appearance = .dark
        try await e.updateSettings(patch: s)
        XCTAssertEqual(t.reloads, 0, "外观不影响 mihomo")
        s.localProxyEnabled = true
        try await e.updateSettings(patch: s)
        XCTAssertEqual(t.reloads, 1)
        XCTAssertTrue(try String(contentsOf: t.configURL, encoding: .utf8).contains("mixed-port: 7890"))
        let latest = await it.next()
        XCTAssertEqual(latest?.appearance, .dark)
        // 新实例读回
        let e2 = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false)
        var it2 = e2.settings().makeAsyncIterator()
        let reread = await it2.next()
        XCTAssertEqual(reread, s)
        s.tun.mtu = 100
        do { try await e.updateSettings(patch: s); XCTFail("非法 MTU") } catch {}
    }

    /// 契约 v0.15 §28：WebRTC 防泄漏默认关；运行中打开 → 重写配置并热重载一次，规则最前面插入 STUN 3478 / 19302 走代理；
    /// 旧设置 JSON 没有该键 → false（宽松解码）。
    func testWebrtcLeakProtectionReloadsAndInjectsRules() async throws {
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: """
            proxies:
              - {name: "hk", server: hk.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000001, udp: true}
              - {name: "jp", server: jp.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000002, udp: true}
            proxy-groups:
              - {name: Proxy, type: select, proxies: [hk, jp]}
            rules:
              - DOMAIN-SUFFIX,cn,DIRECT
              - MATCH,Proxy
            """, fileName: "w.yaml")
        }, tunnel: t)
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/w")
        var it = e.settings().makeAsyncIterator()
        let first = await it.next()
        var s = try XCTUnwrap(first)
        XCTAssertFalse(s.webrtcLeakProtection, "默认关")
        XCTAssertFalse(CoreEngine.runtimeOptions(settings: s, mode: .rule, controllerSocket: "/tmp/x").webrtcLeakProtection)
        try await e.connect()
        XCTAssertFalse(try String(contentsOf: t.configURL, encoding: .utf8).contains("DST-PORT,3478"))

        s.webrtcLeakProtection = true
        XCTAssertTrue(CoreEngine.runtimeOptions(settings: s, mode: .rule, controllerSocket: "/tmp/x").webrtcLeakProtection)
        try await e.updateSettings(patch: s)
        XCTAssertEqual(t.lock.withLock { t.reloads }, 1, "运行中热重载")
        let yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("DST-PORT,3478") && yaml.contains("DST-PORT,19302"), yaml)

        var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: SharedJSON.encoder.encode(s)) as? [String: Any])
        XCTAssertEqual(legacy["webrtc_leak_protection"] as? Bool, true)
        legacy.removeValue(forKey: "webrtc_leak_protection")
        let decoded = try SharedJSON.decoder.decode(ZephyrKit.Settings.self, from: JSONSerialization.data(withJSONObject: legacy))
        XCTAssertFalse(decoded.webrtcLeakProtection, "旧设置没有该键 = 关")
    }

    /// X-P1-5：按需连接 / 受信任 Wi‑Fi 设置要落到系统按需规则：连接前带 create，之后改设置只更新已存在的配置。
    func testOnDemandSettingsReachTunnelPort() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        var it = e.settings().makeAsyncIterator()
        let first = await it.next()
        var s = try XCTUnwrap(first)
        try await e.connect()
        XCTAssertEqual(t.onDemandCalls.last, FakeTunnel.OnDemandCall(onDemand: s.onDemand, trusted: s.trustedWifi,
                                                                     disconnectOnTrusted: s.disconnectOnTrusted, create: true))
        let before = t.onDemandCalls.count
        s.appearance = .dark
        try await e.updateSettings(patch: s)
        XCTAssertEqual(t.onDemandCalls.count, before, "外观不影响按需规则")
        s.onDemand = true
        s.trustedWifi = ["Home"]
        s.disconnectOnTrusted = true
        try await e.updateSettings(patch: s)
        XCTAssertEqual(t.onDemandCalls.last, FakeTunnel.OnDemandCall(onDemand: true, trusted: ["Home"], disconnectOnTrusted: true, create: false))
    }

    /// 契约 §16.a③：底层网络变化后，前台场景故障探测立即跑下一轮（不等 60 s）。
    func testNetworkChangeTriggersImmediateFailoverRound() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        let sub = Task { for await _ in e.sceneFailovers() {} }
        defer { sub.cancel() }
        try await Task.sleep(nanoseconds: 300_000_000)   // 等订阅建立
        let before = t.lock.withLock { t.statusChecks }
        t.networkChange.yield()
        let deadline = Date().addingTimeInterval(5)
        while t.lock.withLock({ t.statusChecks }) == before, Date() < deadline {
            try await Task.sleep(nanoseconds: 50_000_000)
        }
        XCTAssertGreaterThan(t.lock.withLock { t.statusChecks }, before, "网络变化后应立即检查连接并探测")
    }

    func testLogsFromTunnel() async throws {
        let (e, _) = make()
        var it = e.logs(minLevel: .warning).makeAsyncIterator()
        let a = await it.next(), b = await it.next()
        XCTAssertEqual(a, LogLine(at: 5, level: .warning, message: "dial timeout"))
        XCTAssertEqual(b?.level, .error)
    }

    func testGlobalNodeReloadsAndLandsInConfig() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let q = try await e.queryNodes(query: "")
        let id = try await e.nodeRows(token: q.token, offset: 0, limit: 1).rows[0].id
        try await e.connect()
        let x = try await e.setGlobalNode(id: id)
        XCTAssertNil(x.sceneId)
        XCTAssertFalse(x.affectedApps.isEmpty)
        XCTAssertEqual(t.reloads, 1)
        _ = try await e.setGlobalNode(id: id)
        XCTAssertEqual(t.reloads, 1, "已在配置里不重载")
    }

    func testUsageTodayFromLedger() async throws {
        let (e, _) = make()
        let u = await e.usageToday()
        XCTAssertEqual(u.todayBytes, 1_500)
        XCTAssertEqual(u.hourly.count, 24)
        XCTAssertEqual(u.onlineMillisToday, 7_200_000)
        XCTAssertEqual(u.regionsToday, 0)
    }

    func testCommandSuggestionsReal() async throws {
        let (e, _) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let empty = await e.commandSuggestions(input: "")
        XCTAssertEqual(empty.first?.kind, .toggleConnection)
        XCTAssertTrue(empty.contains { $0.kind == .openPage && $0.subtitle == "1 个订阅" })
        let host = await e.commandSuggestions(input: "example.com")
        XCTAssertEqual(host.first?.kind, .testRule)
        XCTAssertEqual(host.first?.subtitle, "第 2 层 → 直连", "\(host)")
        let mode = await e.commandSuggestions(input: "全局")
        XCTAssertTrue(mode.contains { $0.kind == .switchMode && $0.payload == "global" })
        let hk = await e.commandSuggestions(input: "香港")
        XCTAssertTrue(hk.contains { $0.kind == .openNodeQuery }, "\(hk)")
        XCTAssertLessThanOrEqual(hk.count, 8)
        XCTAssertTrue(CoreEngine.looksLikeHost("1.2.3.4") && CoreEngine.looksLikeHost("2001:db8::1") && !CoreEngine.looksLikeHost("香港 iplc"))
    }

    /// 命令建议文案走 ZL：未设 bundle 时输出中文原文；每个键都在 App/Localizable.xcstrings 里有英文译文。
    func testCommandSuggestionStringsLocalized() throws {
        XCTAssertEqual(CoreEngine.switchModeTitle(.global), "切换到全局模式")
        XCTAssertEqual(CoreEngine.switchModeTitle(.rule), "切换到规则模式")
        XCTAssertEqual(CoreEngine.switchModeTitle(.direct), "切换到直连模式")
        let catalog = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("App/Localizable.xcstrings")
        let json = try JSONSerialization.jsonObject(with: Data(contentsOf: catalog)) as? [String: Any]
        let strings = try XCTUnwrap(json?["strings"] as? [String: Any])
        let keys = ["断开连接", "连接", "当前已连接", "当前未连接", "切到 %@", "github.com 走哪条规则？", "测试规则",
                    "切换到全局模式", "切换到规则模式", "切换到直连模式", "%@ 个订阅", "第 %lld 层", "其余流量", "直连",
                    "已拦截", "场景 · %@", "测试规则 %@", "在节点库中查找“%@”", "%@ 个节点"]
            + CoreEngine.commandPages.map(\.0)
        for k in keys {
            let en = ((strings[k] as? [String: Any])?["localizations"] as? [String: Any])?["en"]
            XCTAssertNotNil(en, "缺英文译文：\(k)")
        }
    }

    func testRuleProvidersFetchedAndCompiled() async throws {
        let sub = """
        proxies:
          - {name: a, server: a.example, port: 443, type: trojan, password: p}
        rule-providers:
          openai: {type: http, behavior: domain, url: 'https://rules.example/openai.yaml', interval: 86400}
        rules:
          - RULE-SET,openai,a
          - MATCH,DIRECT
        """
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { url in
            url.host == "rules.example" ? CoreEngine.FetchedBody(body: "payload:\n  - '+.openai.com'\n") : CoreEngine.FetchedBody(body: sub, fileName: "S.yaml")
        })
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/s")
        let n = await e.refreshRuleProviders(force: true)
        XCTAssertEqual(n, 1)
        let t = try await e.testRule(input: "api.openai.com")
        XCTAssertEqual(t.layerIndex, 2)
        XCTAssertEqual(t.policy, "a")
        let st = await e.ruleStats()
        XCTAssertEqual(st.layers.count, 3)
    }

    /// states() 永不出值时 currentStatus 不挂起，按 disconnected 处理（热重载不会卡住订阅更新）。
    func testCurrentStatusDoesNotHang() async {
        final class Silent: TunnelPort, @unchecked Sendable {
            let configURL = URL(fileURLWithPath: "/dev/null")
            let controllerSocketPath = "/nonexistent.sock"
            func states() -> AsyncStream<ConnectionState> { AsyncStream { _ in } }
            func start() async throws {}
            func stop() async throws {}
            func setMode(_ mode: ZephyrKit.ProxyMode) async throws {}
            func rate() async -> (up: Int64, down: Int64)? { nil }
            func reloadConfig() async throws {}
            func urlTest(proxiesJSON: String, url: String, timeoutMs: Int32) async -> String? { nil }
            func usageToday() async -> (hourly: [Int64], onlineMillis: Int64)? { nil }
            func logs(since: Int64, minLevel: String, limit: Int32) async -> String? { nil }
        }
        let t0 = Date()
        let st = await Silent().currentStatus()
        XCTAssertEqual(st, .disconnected)
        XCTAssertLessThan(Date().timeIntervalSince(t0), 5)
        let f = FakeTunnel(dir: dir)
        f.status = .connected
        let st2 = await f.currentStatus()
        XCTAssertEqual(st2, .connected)
    }

    /// 未连接时的 TCP 握手测速：本机监听端口可测出耗时，无人监听的端口为 -1。
    func testTcpHandshake() async throws {
        let listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { c in c.start(queue: .global()); c.cancel() }
        // CI 并行模拟器克隆偶尔要 5 s 以上才把 listener 置为 ready（14:07 #107 一次）；放宽到 20 s，
        // 仍未就绪（或 failed）则跳过：这里测的是 tcpHandshake，不是宿主网络栈。
        let ready = expectation(description: "listener")
        ready.assertForOverFulfill = false
        nonisolated(unsafe) var isReady = false
        listener.stateUpdateHandler = { state in
            switch state {
            case .ready: isReady = true; ready.fulfill()
            case .failed, .cancelled: ready.fulfill()
            default: break
            }
        }
        listener.start(queue: .global())
        _ = await XCTWaiter.fulfillment(of: [ready], timeout: 20)  // 超时不记失败，下方据 isReady 跳过
        defer { listener.cancel() }
        guard isReady, let port = listener.port?.rawValue else {
            throw XCTSkip("NWListener 未就绪（CI 模拟器偶发），跳过握手断言")
        }
        let ms = await CoreEngine.tcpHandshake(host: "127.0.0.1", port: port)
        XCTAssertGreaterThanOrEqual(ms, 1)
        listener.cancel()
        let closed = await CoreEngine.tcpHandshake(host: "127.0.0.1", port: 1, timeout: 2)
        XCTAssertEqual(closed, -1)
    }

    func testMemberIdIsStable() {
        XCTAssertEqual(CoreEngine.memberId(group: "Proxy", name: "香港 01"), CoreEngine.memberId(group: "Proxy", name: "香港 01"))
        XCTAssertNotEqual(CoreEngine.memberId(group: "Proxy", name: "香港 01"), CoreEngine.memberId(group: "Video", name: "香港 01"))
        XCTAssertNotEqual(CoreEngine.memberId(group: "ab", name: "c"), CoreEngine.memberId(group: "a", name: "bc"))
    }

    /// 契约 §15.e：核心测速有效期启动时按设置下发，设置变更时跟随；场景带 scanQuery。
    func testLatencyTtlFollowsSettings() async throws {
        let (e, _) = make()
        let core = try XCTUnwrap(e.core)
        XCTAssertEqual(core.latencyTtlHours(), 24)
        var s = e.loadSettings()
        s.latencyTtlHours = 6
        try await e.updateSettings(patch: s)
        XCTAssertEqual(core.latencyTtlHours(), 6)
        let reopened = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false)
        XCTAssertEqual(reopened.core?.latencyTtlHours(), 6, "重启后按落盘设置下发")
    }

    private static func subBody(_ tag: String) -> String {
        """
        proxies:
          - {name: "\(tag) 01", server: \(tag)1.example, port: 443, type: trojan, password: p}
        rules:
          - DOMAIN-SUFFIX,only-\(tag).example,DIRECT
          - MATCH,DIRECT
        """
    }

    /// #1 真机反馈（2026-11-25）：当前订阅 = 列表第一个（契约 §14，与规则页第 2 层同源）。
    /// 第一个导入的订阅（含引导页导入，同走 importSubscription）连接即用；删除当前订阅后由下一个接替。
    func testCurrentSubscriptionIsFirstAndFallsBackOnDelete() async throws {
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { url in
            let tag = url.host?.hasPrefix("b.") == true ? "b" : "a"
            return CoreEngine.FetchedBody(body: CoreEngineLiveTests.subBody(tag), fileName: "\(tag.uppercased()).yaml")
        }, tunnel: t)
        let a = try await e.importSubscription(source: .url, payload: "https://a.example.com/sub")
        let b = try await e.importSubscription(source: .url, payload: "https://b.example.com/sub")

        // 第一个导入的订阅自动成为当前订阅，导入后立即可连接。
        var it = e.subscriptions().makeAsyncIterator()
        let listed = await it.next()
        XCTAssertEqual(listed?.map(\.id), [a.id, b.id])
        try await e.connect()
        var yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("only-a.example"), "连接用第一个订阅")
        XCTAssertFalse(yaml.contains("only-b.example"))
        try await e.disconnect()

        // 删除当前订阅：下一个自动接替。
        try await e.deleteSubscription(id: a.id)
        var it2 = e.subscriptions().makeAsyncIterator()
        let remaining = await it2.next()
        XCTAssertEqual(remaining?.first?.id, b.id)
        try await e.connect()
        yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("only-b.example"), "删除当前订阅后改用下一个")
        XCTAssertFalse(yaml.contains("only-a.example"))
        try await e.disconnect()
    }

    // MARK: - §16.b③ 场景切换失败回滚（#380 clearSceneSelection）

    private func sceneNow(_ e: CoreEngine, _ id: String) async -> ZephyrKit.Scene? {
        var it = e.scenes().makeAsyncIterator()
        return await it.next()?.first { $0.id == id }
    }

    private func nodeIds(_ e: CoreEngine) async throws -> [String: NodeId] {
        let q = try await e.queryNodes(query: "")
        let rows = try await e.nodeRows(token: q.token, offset: 0, limit: 10).rows
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.name, $0.id) })
    }

    /// 首次选择（previous == nil）后重载失败：清回“未选”，来源恢复原值（不留在 manual）。
    func testFirstSceneChangeReloadFailureClearsSelectionAndRestoresSource() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        let ids = try await nodeIds(e)
        let before0 = await sceneNow(e, "ai")
        let before = try XCTUnwrap(before0)
        XCTAssertEqual(before.selected.id, CoreEngine.unselected.id, "导入后场景尚未选择")
        XCTAssertNotEqual(before.source, .manual)

        t.lock.withLock { t.failReload = true }
        do { try await e.applySceneChange(sceneId: "ai", nodeId: try XCTUnwrap(ids["东京 03"])); XCTFail("重载失败应抛") } catch {}
        let after0 = await sceneNow(e, "ai")
        let after = try XCTUnwrap(after0)
        XCTAssertEqual(after.selected.id, CoreEngine.unselected.id, "回到未选，不停在新节点")
        XCTAssertEqual(after.source, before.source, "来源恢复原值")
    }

    /// 有原节点时：重载失败写回原节点与原来源（行为同 Android / 鸿蒙）。
    func testSceneChangeReloadFailureRestoresPreviousNode() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        let ids = try await nodeIds(e)
        let hk = try XCTUnwrap(ids["香港 01"]), jp = try XCTUnwrap(ids["东京 03"])
        try await e.applySceneChange(sceneId: "ai", nodeId: hk)
        try await e.setSceneSource(sceneId: "ai", source: .subscriptionGroup)
        let before0 = await sceneNow(e, "ai")
        let before = try XCTUnwrap(before0)
        XCTAssertEqual(before.selected.id, hk)
        XCTAssertEqual(before.source, .subscriptionGroup)

        t.lock.withLock { t.failReload = true }
        do { try await e.applySceneChange(sceneId: "ai", nodeId: jp); XCTFail("重载失败应抛") } catch {}
        let after0 = await sceneNow(e, "ai")
        let after = try XCTUnwrap(after0)
        XCTAssertEqual(after.selected.id, hk, "写回原节点")
        XCTAssertEqual(after.source, .subscriptionGroup, "来源恢复原值")

        t.lock.withLock { t.failReload = false }
        try await e.applySceneChange(sceneId: "ai", nodeId: jp)
        let ok0 = await sceneNow(e, "ai")
        let ok = try XCTUnwrap(ok0)
        XCTAssertEqual(ok.selected.id, jp, "成功时照常切换")
        XCTAssertEqual(ok.source, .manual)
    }

    /// 有原节点、热切换（成员在组内）而控制口不可达：selectInGroup 失败同样写回原节点。
    /// 热备是否含同地区节点由核心排序决定；不是热切换时走重载（成功）路径，不抛。
    func testSceneChangeSelectFailureRestoresPreviousNode() async throws {
        let (e, _) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        let ids = try await nodeIds(e)
        let hk1 = try XCTUnwrap(ids["香港 01"]), hk2 = try XCTUnwrap(ids["香港 02"])
        try await e.applySceneChange(sceneId: "ai", nodeId: hk1)
        do {
            try await e.applySceneChange(sceneId: "ai", nodeId: hk2)
            let s0 = await sceneNow(e, "ai")
        let s = try XCTUnwrap(s0)
            XCTAssertEqual(s.selected.id, hk2)
        } catch {
            let s0 = await sceneNow(e, "ai")
        let s = try XCTUnwrap(s0)
            XCTAssertEqual(s.selected.id, hk1, "热切换失败写回原节点")
            XCTAssertEqual(s.source, .manual)
        }
    }

    /// 未连接：只改核心与配置，不探控制口、不回滚。
    func testSceneChangeWhileDisconnectedKeepsSelection() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let ids = try await nodeIds(e)
        let hk1 = try XCTUnwrap(ids["香港 01"]), hk2 = try XCTUnwrap(ids["香港 02"])
        try await e.applySceneChange(sceneId: "ai", nodeId: hk1)
        try await e.applySceneChange(sceneId: "ai", nodeId: hk2)
        let s0 = await sceneNow(e, "ai")
        let s = try XCTUnwrap(s0)
        XCTAssertEqual(s.selected.id, hk2)
        XCTAssertEqual(t.reloads, 0)
    }
}
