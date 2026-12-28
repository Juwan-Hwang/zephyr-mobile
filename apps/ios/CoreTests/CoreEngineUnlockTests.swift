// 契约 §24 解锁检测（iOS）：监听 JSON 解析、socks5h 地址、隧道未连接不检测、监听无论成败都关闭、部分检测并入旧结果。

import XCTest
import ZephyrKit

final class CoreEngineUnlockTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("unlock-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func make() -> (CoreEngine, FakeTunnel) {
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: CoreEngineTests.yaml, fileName: "Demo.yaml")
        }, tunnel: t)
        return (e, t)
    }

    func testProbeListenerParse() throws {
        let l = try ProbeListener.parse(#"{"id":"ab","port":53211,"user":"u1","pass":"p@ss/w"}"#)
        XCTAssertEqual(l, ProbeListener(id: "ab", port: 53211, user: "u1", pass: "p@ss/w"))
        XCTAssertEqual(l.proxyURL, "socks5h://u1:p%40ss%2Fw@127.0.0.1:53211")
        XCTAssertThrowsError(try ProbeListener.parse(#"{"error":"too many listeners"}"#))
        XCTAssertThrowsError(try ProbeListener.parse(#"{"id":"ab","port":0,"user":"u","pass":"p"}"#))
        XCTAssertThrowsError(try ProbeListener.parse("not json"))
    }

    func testCatalogComesFromCore() async {
        let (e, _) = make()
        let catalog = await e.unlockCatalog()
        XCTAssertFalse(catalog.isEmpty)
        XCTAssertEqual(Set(catalog.map(\.id)).count, catalog.count, "id 唯一")
    }

    /// §24.d：隧道未连接 → not_running，不碰扩展。
    func testNeedsConnectedTunnel() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let id = try await firstNode(e)
        do { _ = try await e.runUnlockCheck(nodeId: id, ids: []); XCTFail("未连接应抛") } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .notRunning)
        }
        XCTAssertTrue(t.lock.withLock { t.probeDefs.isEmpty })
    }

    /// 扩展回 `{"error"}`：抛错，且没有需要关闭的监听。
    func testListenerErrorThrows() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        t.lock.withLock { t.probeReply = #"{"error":"limit"}"# }
        let id = try await firstNode(e)
        do { _ = try await e.runUnlockCheck(nodeId: id, ids: []); XCTFail("应抛") } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .internal)
        }
        let defs = t.lock.withLock { t.probeDefs }
        XCTAssertEqual(defs.count, 1)
        XCTAssertTrue(defs[0].contains("server"), "单节点代理定义：\(defs[0])")
        XCTAssertTrue(t.lock.withLock { t.probeClosed.isEmpty })
    }

    /// 监听端口连不上（127.0.0.1:1）：单项失败不抛错（undetermined），结果落盘，监听被关闭；部分检测并入旧结果。
    func testRunRecordsAndClosesListener() async throws {
        let (e, t) = make()
        _ = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        let id = try await firstNode(e)
        let catalog = await e.unlockCatalog()
        let first = try XCTUnwrap(catalog.first).id
        let got = try await e.runUnlockCheck(nodeId: id, ids: [first])
        XCTAssertEqual(got.map(\.id), [first])
        XCTAssertEqual(got.first?.verdict, .undetermined)
        XCTAssertEqual(t.lock.withLock { t.probeClosed }, ["p1"], "无论成败都关闭监听")
        let saved = await e.unlockResults(nodeId: id)
        XCTAssertEqual(saved.map(\.id), [first])

        if catalog.count > 1 {
            let second = catalog[1].id
            let merged = try await e.runUnlockCheck(nodeId: id, ids: [second])
            XCTAssertEqual(merged.map(\.id), [first, second], "并入旧结果，按目录顺序")
            let saved2 = await e.unlockResults(nodeId: id)
            XCTAssertEqual(saved2.map(\.id), [first, second])
        }
    }

    func testKitMergingKeepsCatalogOrder() {
        func r(_ id: String, _ v: ZephyrKit.UnlockVerdict) -> ZephyrKit.UnlockResult {
            ZephyrKit.UnlockResult(id: id, name: id, category: .ai, surface: .web, verdict: v, basis: .serviceResponse)
        }
        let merged = ZephyrKit.UnlockResult.merging([r("b", .available), r("gone", .available)], with: [r("a", .restricted), r("b", .partial)],
                                                     order: ["a", "b", "c"])
        XCTAssertEqual(merged.map(\.id), ["a", "b"])
        XCTAssertEqual(merged.map(\.verdict), [.restricted, .partial])
    }

    private func firstNode(_ e: CoreEngine) async throws -> NodeId {
        let q = try await e.queryNodes(query: "")
        let page = try await e.nodeRows(token: q.token, offset: 0, limit: 1)
        return try XCTUnwrap(page.rows.first?.id)
    }
}
