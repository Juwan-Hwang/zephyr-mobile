// CoreEngine 端到端（iOS 模拟器上跑真 Rust 核心）：导入 → 建库 → 查询/分页 → 规则 → 场景 → 删除。
// 订阅正文由桩 fetcher 提供，不走网络。

import XCTest
import ZephyrKit


final class CoreEngineTests: XCTestCase {

    static let yaml = """
    proxies:
      - {name: "香港 01", server: hk1.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000001}
      - {name: "香港 02", server: hk2.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000002}
      - {name: "东京 03", server: jp3.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000003}
      - {name: "洛杉矶 04", server: us4.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000004}
    rules:
      - DOMAIN-SUFFIX,example.com,DIRECT
      - MATCH,DIRECT
    """

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("core-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func engine() -> CoreEngine {
        CoreEngine(dataDir: dir, mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: CoreEngineTests.yaml, userInfo: "upload=100; download=900; total=10000; expire=1800000000",
                                   fileName: "Demo.yaml")
        })
    }

    func testCoreLoadsAndStartsEmpty() async throws {
        let e = engine()
        XCTAssertTrue(e.isNative, "Rust 核心应能在模拟器加载")
        let idx = await e.nodeIndex()
        XCTAssertEqual(idx.total, 0)
        let summary = await e.subscriptionsSummary()
        XCTAssertEqual(summary.count, 0)
    }

    func testImportQueryRowsDelete() async throws {
        let e = engine()
        let sub = try await e.importSubscription(source: .url, payload: "https://sub.example.com/api?token=x")
        XCTAssertEqual(sub.name, "Demo")
        XCTAssertEqual(sub.nodeCount, 4)

        let idx = await e.nodeIndex()
        XCTAssertEqual(idx.total, 4)
        XCTAssertFalse(idx.sections.isEmpty)

        let all = try await e.queryNodes(query: "")
        XCTAssertEqual(all.total, 4)
        let page = try await e.nodeRows(token: all.token, offset: 0, limit: 500)
        XCTAssertEqual(page.rows.count, 4)
        XCTAssertEqual(Set(page.rows.map(\.name)), ["香港 01", "香港 02", "东京 03", "洛杉矶 04"])

        let hk = try await e.queryNodes(query: "香港")
        XCTAssertEqual(hk.total, 2)

        let storage = await e.storage()
        XCTAssertGreaterThan(storage.nodesBytes, 0)

        try await e.deleteSubscription(id: sub.id)
        let after = await e.nodeIndex()
        XCTAssertEqual(after.total, 0)
    }

    func testStaleTokenIsTransparentAfterRebuild() async throws {
        let e = engine()
        let sub = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let q = try await e.queryNodes(query: "")
        _ = try await e.updateSubscription(id: sub.id) // 重建库，旧 token 失效
        let page = try await e.nodeRows(token: q.token, offset: 0, limit: 2)
        XCTAssertEqual(page.rows.count, 2, "旧 token 自动换新继续翻页")
    }

    func testWritesTunnelConfigWithFDSentinel() async throws {
        let e = engine()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let url = dir.appendingPathComponent("tunnel/config.yaml")
        try await e.writeTunnelConfig(to: url, controllerSocket: "/tmp/zm.sock")
        let yaml = try String(contentsOf: url, encoding: .utf8)
        XCTAssertTrue(yaml.contains("file-descriptor: -1"), "PacketTunnel 依赖该哨兵文本")
        XCTAssertTrue(yaml.contains("external-controller-unix: /tmp/zm.sock"))
        XCTAssertTrue(yaml.contains("hk1.example"))
    }

    /// 契约 v0.11 §23.c：日志行格式；空列表不记。
    func testRuntimeConfigNotesLine() {
        XCTAssertNil(CoreEngine.runtimeConfigNotesLine([]))
        XCTAssertEqual(CoreEngine.runtimeConfigNotesLine(["hosts", "sniffer(enable=true)"]),
                       "runtime config keeps subscription keys: hosts, sniffer(enable=true)")
    }

    /// 契约 v0.11 §23.c：写隧道配置（start / reload 共用）时，订阅保留的 DNS / hosts / sniffer 键名进 App 日志，不含取值。
    func testWriteTunnelConfigLogsRetainedSubscriptionKeys() async throws {
        let body = CoreEngineTests.yaml + """

        hosts:
          example.internal: 10.0.0.1
        sniffer:
          enable: false
        """
        let e = CoreEngine(dataDir: dir, mockData: false, fetcher: { _ in CoreEngine.FetchedBody(body: body, fileName: "Demo.yaml") })
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.writeTunnelConfig(to: dir.appendingPathComponent("tunnel/config.yaml"), controllerSocket: "/tmp/zm.sock")
        let line = await withDeadline(5) { () -> LogLine? in
            for await l in e.appLogs(minLevel: .info) where l.message.hasPrefix("runtime config keeps subscription keys:") { return l }
            return nil
        }
        XCTAssertEqual(line?.level, .info)
        XCTAssertEqual(line?.message, "runtime config keeps subscription keys: hosts, sniffer(enable=false)")
        XCTAssertFalse(line?.message.contains("10.0.0.1") ?? true, "只有键名，不含取值")
    }

    /// 契约 v0.12 §25.f / §25.g：runtimeOptions 把内核目录原样带给核心；不传为 nil（核心回落后缀策略）。
    func testRuntimeOptionsCarriesKernelHome() {
        let with = CoreEngine.runtimeOptions(settings: nil, mode: .rule, controllerSocket: "/tmp/zm.sock", kernelHome: "/tmp/core")
        XCTAssertEqual(with.kernelHome, "/tmp/core")
        let without = CoreEngine.runtimeOptions(settings: nil, mode: .rule, controllerSocket: "/tmp/zm.sock")
        XCTAssertNil(without.kernelHome)
    }

    static let proxyMatchYaml = """
    proxies:
      - {name: "香港 01", server: hk1.example, port: 443, type: vless, uuid: 00000000-0000-0000-0000-000000000001}
    proxy-groups:
      - {name: Proxy, type: select, proxies: ["香港 01"]}
    rules:
      - MATCH,Proxy
    """

    /// 写隧道配置时，config.yaml 所在目录（= zm_start 的 home_dir，iOS 为 AppGroup.coreDirectory）作为 kernelHome 传给核心：
    /// 用户填了境外 fallback（§25.b 触发）时，目录里有非空 GeoSite.dat → 国内分流用 geosite:cn；没有 → 后缀策略 +.cn。
    func testWriteTunnelConfigPassesConfigDirectoryAsKernelHome() async throws {
        func write(geoSite: Bool) async throws -> String {
            let root = dir.appendingPathComponent(UUID().uuidString, isDirectory: true)
            let home = root.appendingPathComponent("core", isDirectory: true)
            try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
            if geoSite { try Data(repeating: 1, count: 64).write(to: home.appendingPathComponent("GeoSite.dat")) }
            let e = CoreEngine(dataDir: root.appendingPathComponent("data"), mockData: false, fetcher: { _ in
                CoreEngine.FetchedBody(body: CoreEngineTests.proxyMatchYaml, fileName: "Demo.yaml")
            })
            _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
            var it = e.settings().makeAsyncIterator()
            let first = await it.next()
            var s = try XCTUnwrap(first)
            s.dns.fallback = ["https://dns.google/dns-query"]
            try await e.updateSettings(patch: s)
            let url = home.appendingPathComponent("config.yaml")
            try await e.writeTunnelConfig(to: url, controllerSocket: "/tmp/zm.sock")
            return try String(contentsOf: url, encoding: .utf8)
        }
        let withGeo = try await write(geoSite: true)
        XCTAssertTrue(withGeo.contains("respect-rules: true"), "§25.b 已触发")
        XCTAssertTrue(withGeo.contains("geosite:cn"), "内核目录有 GeoSite.dat：国内域名按 geosite:cn 直连国内 DNS")
        let withoutGeo = try await write(geoSite: false)
        XCTAssertTrue(withoutGeo.contains("respect-rules: true"))
        if !withoutGeo.contains("GEOSITE,") {
            XCTAssertFalse(withoutGeo.contains("geosite:cn"), "没有 GeoSite.dat 且订阅不用 geosite：不让内核去下载它")
            XCTAssertTrue(withoutGeo.contains("+.cn"), "回落后缀策略")
        }
    }

    func testTunnelConfigNeedsSubscription() async {
        let e = engine()
        do {
            try await e.writeTunnelConfig(to: dir.appendingPathComponent("c.yaml"), controllerSocket: "/tmp/zm.sock")
            XCTFail("无订阅应失败")
        } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .subscriptionNotFound, "没有订阅不是订阅坏了（契约 §16 ②）")
        } catch { XCTFail("\(error)") }
    }

    func testRejectsNonLinkFromQR() async {
        let e = engine()
        do {
            _ = try await e.importSubscription(source: .qr, payload: "hello")
            XCTFail("应拒绝")
        } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .subscriptionInvalid)
        } catch {
            XCTFail("\(error)")
        }
    }

    func testContentDispositionAndDefaultName() {
        XCTAssertEqual(CoreEngine.defaultName(URL(string: "https://api.flyairport.net/sub")), "Flyairport")
        XCTAssertEqual(CoreEngine.defaultName(nil), "本地配置")
    }

    /// #1 A 2026-11-22 20:43：ms < 0 → -1（超时），ms ≥ 0 → 原值（0 ms 不是未测）。
    func testLatencyMappingKeepsTimeoutAndZero() {
        XCTAssertEqual(CoreEngine.latency(-1), -1)
        XCTAssertEqual(CoreEngine.latency(-5000), -1)
        XCTAssertEqual(CoreEngine.latency(0), 0)
        XCTAssertEqual(CoreEngine.latency(38), 38)
    }
}

/// 契约 §20：App 在写隧道配置时把核心的 geosite.dat / geoip.dat 补进内核目录（只拷缺的，不覆盖）。
final class SeedKernelGeodataTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("seed-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testSeedsMissingAndKeepsExisting() async throws {
        let data = dir.appendingPathComponent("core")
        let kernel = dir.appendingPathComponent("kernel")
        let e = CoreEngine(dataDir: data, mockData: false)
        XCTAssertTrue(e.isNative)
        let none = await e.seedKernelGeodata(kernelHome: kernel)
        XCTAssertEqual(none, [], "核心还没下载过 dat：什么都不拷")

        let geo = data.appendingPathComponent("geo")
        try FileManager.default.createDirectory(at: geo, withIntermediateDirectories: true)
        try Data("site".utf8).write(to: geo.appendingPathComponent("geosite.dat"))
        try Data("ip".utf8).write(to: geo.appendingPathComponent("geoip.dat"))
        try FileManager.default.createDirectory(at: kernel, withIntermediateDirectories: true)
        try Data("bundled".utf8).write(to: kernel.appendingPathComponent("GeoSite.dat"))

        let copied = await e.seedKernelGeodata(kernelHome: kernel)
        XCTAssertEqual(copied, ["GeoIP.dat"])
        XCTAssertEqual(try String(contentsOf: kernel.appendingPathComponent("GeoSite.dat"), encoding: .utf8), "bundled", "已有的不覆盖")
        XCTAssertEqual(try String(contentsOf: kernel.appendingPathComponent("GeoIP.dat"), encoding: .utf8), "ip")
        let again = await e.seedKernelGeodata(kernelHome: kernel)
        XCTAssertEqual(again, [])
    }
}
