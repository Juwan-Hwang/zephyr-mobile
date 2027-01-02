// 契约 §27.i / §27.j / §27.k：sing-box 运行配置的 App 侧（iOS 模拟器上跑真 Rust 核心，渲染器 feature singbox 默认开）。
// 资源拉取由桩提供，不走网络；SingboxResources 的缓存 / 镜像 / 上限 / 落盘单独测。

import XCTest
import ZephyrKit

final class SingboxResourcesTests: XCTestCase {

    private func res(_ key: String, url: String? = nil, mirror: String? = nil, max: UInt64? = nil, interval: UInt64 = 3600) -> KernelResource {
        KernelResource(key: key, kind: .ruleSet, url: url ?? "https://x.example/\(key)", mirrorUrl: mirror, format: "srs",
                       behavior: nil, maxBytes: max, intervalSecs: interval, detour: nil)
    }

    private final class Box<T>: @unchecked Sendable {
        let lock = NSLock()
        var value: T
        init(_ v: T) { value = v }
        func with<R>(_ f: (inout T) -> R) -> R { lock.withLock { f(&value) } }
    }

    func testMirrorFirstThenURL() async throws {
        let calls = Box<[String]>([])
        let out = try await SingboxResources().gather([res("a", mirror: "https://m.example/a")]) { u, _ in
            calls.with { $0.append(u.absoluteString) }
            if u.host == "m.example" { throw URLError(.timedOut) }
            return Data([1])
        }
        XCTAssertEqual(calls.value, ["https://m.example/a", "https://x.example/a"])
        XCTAssertEqual(out.map(\.key), ["a"])
    }

    func testCachedUntilInterval() async throws {
        let now = Box(Date(timeIntervalSince1970: 0))
        let g = SingboxResources { now.value }
        let n = Box(0)
        let list = [res("a", interval: 10)]
        _ = try await g.gather(list) { _, _ in n.with { $0 += 1 }; return Data([1]) }
        now.with { $0 = Date(timeIntervalSince1970: 9) }
        _ = try await g.gather(list) { _, _ in n.with { $0 += 1 }; return Data([1]) }
        XCTAssertEqual(n.value, 1, "interval 内复用缓存")
        now.with { $0 = Date(timeIntervalSince1970: 11) }
        let out = try await g.gather(list) { _, _ in n.with { $0 += 1 }; return Data([2]) }
        XCTAssertEqual(n.value, 2)
        XCTAssertEqual(out.first?.bytes, Data([2]))
    }

    func testStaleCacheWhenOffline_noCacheLeavesOut() async throws {
        let now = Box(Date(timeIntervalSince1970: 0))
        let g = SingboxResources { now.value }
        _ = try await g.gather([res("a", interval: 1)]) { _, _ in Data([7]) }
        now.with { $0 = Date(timeIntervalSince1970: 5) }
        let out = try await g.gather([res("a", interval: 1), res("b")]) { _, _ in throw URLError(.notConnectedToInternet) }
        XCTAssertEqual(out.map(\.key), ["a"], "拉不到：用过期缓存；没有缓存就不给，由 core 报缺哪个 key")
        XCTAssertEqual(out.first?.bytes, Data([7]))
    }

    func testOverMaxBytesDropped() async throws {
        let out = try await SingboxResources().gather([res("a", max: 2)]) { _, _ in Data(count: 3) }
        XCTAssertTrue(out.isEmpty, "超过 size-limit 不截断、不交回")
    }

    func testAggregateCapAndCachePrune() async throws {
        let g = SingboxResources()
        let half = Int(SingboxResources.defaultMaxBytes / 2) + 1
        let out = try await g.gather([res("a"), res("b")]) { _, _ in Data(count: half) }
        XCTAssertEqual(out.map(\.key), ["a"], "合计不超过 128 MiB")
        // 列表里没有 a 了：a 的缓存丢掉，再要 a 必须重新拉
        _ = try await g.gather([res("c")]) { _, _ in Data([1]) }
        let n = Box(0)
        _ = try await g.gather([res("a")]) { _, _ in n.with { $0 += 1 }; return Data([1]) }
        XCTAssertEqual(n.value, 1)
    }

    func testOnlyHTTPSchemes() async throws {
        let calls = Box(0)
        let out = try await SingboxResources().gather([res("a", url: "file:///etc/passwd")]) { _, _ in calls.with { $0 += 1 }; return Data([1]) }
        XCTAssertTrue(out.isEmpty)
        XCTAssertEqual(calls.value, 0)
    }

    func testCancellationIsNotSwallowed() async {
        let now = Box(Date(timeIntervalSince1970: 0))
        let g = SingboxResources { now.value }
        _ = try? await g.gather([res("a", interval: 1)]) { _, _ in Data([7]) }
        now.with { $0 = Date(timeIntervalSince1970: 5) }
        do {
            _ = try await g.gather([res("a", interval: 1)]) { _, _ in throw CancellationError() }
            XCTFail("取消不能退回过期缓存")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testSafePaths() {
        XCTAssertTrue(SingboxResources.safePath("abc.srs"))
        XCTAssertTrue(SingboxResources.safePath("d/abc.srs"))
        for bad in ["", "/x", "../x", "a/../b", "./a", "a//b", "a\\b", "a\u{0}b", "a/"] {
            XCTAssertFalse(SingboxResources.safePath(bad), bad)
        }
    }

    func testWriteFilesAtomicAndRejectsUnsafe() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent("sb-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: home) }
        try SingboxResources.writeFiles(home: home, files: [KernelFile(relativePath: "a.srs", bytes: Data([1, 2]))])
        try SingboxResources.writeFiles(home: home, files: [KernelFile(relativePath: "a.srs", bytes: Data([3]))])
        XCTAssertEqual(try Data(contentsOf: home.appendingPathComponent("a.srs")), Data([3]))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: home.path), ["a.srs"], "不留临时文件")
        XCTAssertThrowsError(try SingboxResources.writeFiles(home: home, files: [KernelFile(relativePath: "ok", bytes: Data()),
                                                                                  KernelFile(relativePath: "../e", bytes: Data())]))
        XCTAssertFalse(FileManager.default.fileExists(atPath: home.appendingPathComponent("ok").path), "有不安全路径就一个都不写")
    }
}

final class CoreEngineSingboxTests: XCTestCase {

    /// ss + vmess（udp: true）、select / url-test 组；snell 是 sing-box 跑不了的节点（桌面 submorph 判定，§27.e ①）；
    /// GEOIP,CN 需要平台拉 geoip-cn.srs（§27.j），默认 fake-ip 下由 core 改 real-ip（§27.k）。
    static let yaml = """
    proxies:
      - {name: ss1, type: ss, server: ss.example.com, port: 8388, cipher: aes-128-gcm, password: pw, udp: true}
      - {name: vm1, type: vmess, server: vm.example.com, port: 443, uuid: 5a1f0c7e-8d3b-4c2a-9f6e-1b2c3d4e5f60, alterId: 0, cipher: auto, tls: true, udp: true}
      - {name: odd, type: snell, server: sn.example.com, port: 443, psk: k, version: 3}
    proxy-groups:
      - {name: PROXY, type: select, proxies: [AUTO, ss1, vm1, odd]}
      - {name: AUTO, type: url-test, proxies: [ss1, vm1], url: 'https://www.gstatic.com/generate_204', interval: 300}
    rules:
      - DOMAIN-SUFFIX,google.com,PROXY
      - GEOIP,CN,DIRECT
      - MATCH,PROXY
    """

    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sbcore-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: dir)
    }

    private func engine() -> CoreEngine {
        CoreEngine(dataDir: dir.appendingPathComponent("data"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: CoreEngineSingboxTests.yaml, fileName: "S.yaml")
        }, credentialDefaults: UserDefaults(suiteName: "sb-\(UUID().uuidString)")!)
    }

    /// 合法 .srs：桌面 #2990 起按内容完整解析（契约 §27.m），用 vendor/zephyr 里 sing-box 1.14.10 生成的 ip.srs 样本（47 字节）。
    private static let srs = Data([0x53, 0x52, 0x53, 0x02, 0x78, 0xda, 0x62, 0x64, 0x60, 0x63, 0x64, 0x80, 0x00, 0x26, 0x16, 0x2e, 0x06, 0x06, 0x06, 0x16, 0xae, 0xff, 0xff, 0xff, 0x0b, 0x28, 0x30, 0xf2, 0xee, 0x60, 0x40, 0x02, 0x60, 0x81, 0xff, 0xc8, 0x80, 0x01, 0x10, 0x00, 0x00, 0xff, 0xff, 0x0e, 0xc4, 0x12, 0x03])

    func testKernelChoices() async {
        XCTAssertEqual(CoreEngine.kernelChoices(rendererAvailable: true, buildHasSingbox: false), [.mihomo])
        XCTAssertEqual(CoreEngine.kernelChoices(rendererAvailable: false, buildHasSingbox: true), [.mihomo])
        XCTAssertEqual(CoreEngine.kernelChoices(rendererAvailable: true, buildHasSingbox: true), [.mihomo, .singbox])
        let e = engine()
        XCTAssertTrue(e.isSingboxRendererAvailable, "iOS 的 core-mobile 默认开 feature singbox（§27.i）")
        XCTAssertFalse(CoreEngine.buildHasSingbox, "测试包的 Info.plist 没有 ZephyrKernels")
        let kernels = await e.availableKernels()
        XCTAssertEqual(kernels, [.mihomo])
    }

    func testPathsAndComparable() throws {
        let cfg = URL(fileURLWithPath: "/g/core/config.yaml")
        XCTAssertEqual(CoreEngine.kernelMarkerURL(configURL: cfg).path, "/g/core/kernel")
        XCTAssertEqual(CoreEngine.singboxConfigURL(configURL: cfg).path, "/g/singbox/config.json")
        XCTAssertEqual(CoreEngine.singboxRunningURL(configURL: cfg).path, "/g/singbox/running.json")
        let a = #"{"b":1,"experimental":{"clash_api":{"external_controller":"127.0.0.1:19190","secret":"aaaa"}}}"#
        let b = #"{"experimental":{"clash_api":{"secret":"bbbb","external_controller":"127.0.0.1:19190"}},"b":1}"#
        XCTAssertEqual(CoreEngine.singboxComparable(a), CoreEngine.singboxComparable(b), "只差 secret 视为相同")
        XCTAssertNotEqual(CoreEngine.singboxComparable(a), CoreEngine.singboxComparable(a.replacingOccurrences(of: "\"b\":1", with: "\"b\":2")))
        XCTAssertNil(CoreEngine.singboxComparable("not json"))
    }

    func testRunningEndpointCache() throws {
        let url = dir.appendingPathComponent("running.json")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let cache = RunningEndpointCache()
        XCTAssertNil(cache.read(url))
        try Data(#"{"tcp":"127.0.0.1:19190","secret":"s1"}"#.utf8).write(to: url)
        XCTAssertEqual(cache.read(url), ClashEndpoint(tcp: "127.0.0.1:19190", secret: "s1"))
        try FileManager.default.removeItem(at: url)
        XCTAssertNil(cache.read(url), "扩展停了、删了 running.json → 回到 unix socket")
    }

    /// 选了 sing-box 但本构建没有：按 mihomo 写配置，标记写 mihomo（§27.a），设置本身保留。
    func testSingboxSettingFallsBackToMihomoWithoutBuildSupport() async throws {
        let e = engine()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/s")
        let current = await e.currentSettings()
        var s = try XCTUnwrap(current)
        s.kernel = .singbox
        try await e.updateSettings(patch: s)
        let url = dir.appendingPathComponent("g/core/config.yaml")
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try await e.writeTunnelConfig(to: url, controllerSocket: dir.appendingPathComponent("zm.sock").path)
        XCTAssertTrue(try String(contentsOf: url, encoding: .utf8).contains("proxies"))
        XCTAssertEqual(try String(contentsOf: CoreEngine.kernelMarkerURL(configURL: url), encoding: .utf8), "mihomo")
        let kept = await e.currentSettings()?.kernel
        XCTAssertEqual(kept, .singbox)
        let dropped = await e.kernelUnsupportedNodes()
        XCTAssertTrue(dropped.isEmpty)
    }

    func testKernelErrorMapping() {
        let u = CoreEngine.kernelError(ZephyrError(code: .ruleInputInvalid, message: "invalid: kernel_unsupported: 组 PROXY 没有成员"))
        XCTAssertEqual(u.code, .kernelUnsupported)
        XCTAssertTrue(u.message.contains("PROXY"), "原文保留进日志")
        XCTAssertEqual(CoreEngine.kernelError(ZephyrError(code: .ruleInputInvalid, message: "invalid: kernel_unavailable: no renderer")).code, .kernelUnavailable)
        XCTAssertEqual(CoreEngine.kernelError(ZephyrError(code: .subscriptionInvalid, message: "bad yaml")).code, .subscriptionInvalid)
    }

    func testRendersWritesFilesAndController() async throws {
        let e = engine()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/s")
        let configURL = dir.appendingPathComponent("singbox/config.json")
        let fetched = SyncedURLs()
        let cfg = try await e.writeSingboxTunnelConfig(to: configURL, controllerSocket: dir.appendingPathComponent("zm.sock").path,
                                                        resources: SingboxResources()) { url, _ in
            fetched.add(url)
            return CoreEngineSingboxTests.srs
        }
        // §27.j：GEOIP,CN → geoip-cn.srs，镜像优先
        XCTAssertEqual(fetched.all.count, 1, "\(fetched.all)")
        XCTAssertEqual(fetched.all.first?.host, "testingcf.jsdelivr.net")
        // §27.d / §27.i ③：loopback TCP 控制口 + 32 位 hex secret
        XCTAssertEqual(cfg.controller, "127.0.0.1:19190")
        XCTAssertEqual(cfg.secret.count, 32)
        XCTAssertTrue(cfg.secret.allSatisfy { $0.isHexDigit && !$0.isUppercase })
        // §27.e ①：snell 剔除
        XCTAssertEqual(cfg.dropped, ["odd"])
        // §27.k：默认 fake-ip 下改 real-ip 并记 note
        XCTAssertTrue(cfg.notes.contains("dns: singbox uses real-ip (fake-ip off)"), "\(cfg.notes)")

        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: configURL)) as? [String: Any])
        let inbounds = try XCTUnwrap(json["inbounds"] as? [[String: Any]])
        let tun = try XCTUnwrap(inbounds.first { $0["type"] as? String == "tun" }, "iOS 传哨兵 fd，渲染出 tun 入站（§30）")
        XCTAssertEqual((tun["address"] as? [String])?.first, "198.18.0.1/30", "与 PacketTunnel 的 NEIPv4Settings 一致（§30.c）")
        XCTAssertEqual(cfg.files.count, 1)
        let file = try XCTUnwrap(cfg.files.first)
        XCTAssertEqual(try Data(contentsOf: configURL.deletingLastPathComponent().appendingPathComponent(file)), CoreEngineSingboxTests.srs,
                       "附件与 config.json 同目录（zs_start 的 home_dir）")
        // 控制面就在写给扩展的 JSON 里（不另写文件，不会错开）
        let ctl = try XCTUnwrap(CoreEngine.singboxController(configJSON: String(decoding: Data(contentsOf: configURL), as: UTF8.self)))
        XCTAssertEqual(ctl.tcp, cfg.controller)
        XCTAssertEqual(ctl.secret, cfg.secret)

        // 每次渲染 secret 都换新（§27.i ③），第二次走缓存不再拉
        let again = try await e.writeSingboxTunnelConfig(to: configURL, controllerSocket: dir.appendingPathComponent("zm.sock").path,
                                                          resources: SingboxResources()) { _, _ in CoreEngineSingboxTests.srs }
        XCTAssertNotEqual(again.secret, cfg.secret)
    }

    func testMissingResourceIsKernelUnsupported() async throws {
        let e = engine()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/s")
        do {
            _ = try await e.singboxTunnelConfig(home: dir.appendingPathComponent("singbox"), controllerSocket: "/tmp/zm.sock",
                                                resources: SingboxResources()) { _, _ in throw URLError(.notConnectedToInternet) }
            XCTFail("拉不到 geoip-cn.srs 应失败")
        } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .kernelUnsupported)
            XCTAssertFalse(err.message.contains("githubusercontent") || err.message.contains("jsdelivr"), "只列 key，不含地址：\(err.message)")
        }
    }

    func testNoSubscription() async {
        do {
            _ = try await engine().singboxTunnelConfig(home: dir.appendingPathComponent("singbox"), controllerSocket: "/tmp/zm.sock",
                                                       resources: SingboxResources()) { _, _ in Data() }
            XCTFail("没有订阅")
        } catch {
            XCTAssertEqual((error as? ZephyrError)?.code, .subscriptionNotFound)
        }
    }
}

private final class SyncedURLs: @unchecked Sendable {
    private let lock = NSLock()
    private var urls: [URL] = []
    func add(_ u: URL) { lock.withLock { urls.append(u) } }
    var all: [URL] { lock.withLock { urls } }
}
