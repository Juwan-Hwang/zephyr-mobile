// 契约 v0.13 §26 订阅覆写脚本（iOS）：试运行不落盘、失败按类别、设置后运行中热重载、重载失败撤销、清除。

import XCTest
import ZephyrKit

final class CoreEngineOverrideScriptTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("script-\(UUID().uuidString)", isDirectory: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func make() -> (CoreEngine, FakeTunnel) {
        let t = FakeTunnel(dir: dir)
        let e = CoreEngine(dataDir: dir.appendingPathComponent("core"), mockData: false, fetcher: { _ in
            CoreEngine.FetchedBody(body: CoreEngineTests.yaml, fileName: "Demo.yaml")
        }, tunnel: t)
        return (e, t)
    }

    /// 去掉第一个节点（香港 01 / hk1.example）。
    static let dropFirst = "function main(config) { config.proxies = config.proxies.slice(1); return config }"

    func testSupportedAndTestDoesNotPersist() async throws {
        let (e, _) = make()
        let supported = await e.overrideScriptSupported()
        guard supported else { throw XCTSkip("本构建不带脚本引擎") }
        let sub = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        let ok = try await e.testOverrideScript(subscriptionId: sub.id, source: Self.dropFirst)
        XCTAssertTrue(ok.ok, "\(ok)")
        XCTAssertEqual(ok.nodeCount, 3)
        XCTAssertEqual(ok.diff?.removedNodes, 1)
        XCTAssertNotNil(ok.outputYaml)
        let none = try await e.overrideScript(subscriptionId: sub.id)
        XCTAssertNil(none, "试运行不落盘")

        let bad = try await e.testOverrideScript(subscriptionId: sub.id, source: "function main(config) { return config ")
        XCTAssertFalse(bad.ok)
        XCTAssertEqual(bad.error, .syntax)
        let noMain = try await e.testOverrideScript(subscriptionId: sub.id, source: "var x = 1")
        XCTAssertEqual(noMain.error, .badReturn)
    }

    func testSetFailureThrowsOverrideInvalidWithKind() async throws {
        let (e, _) = make()
        guard await e.overrideScriptSupported() else { throw XCTSkip("本构建不带脚本引擎") }
        let sub = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        do { _ = try await e.setOverrideScript(subscriptionId: sub.id, source: "function main(c) { throw new Error('x') }"); XCTFail("应抛") }
        catch let err as ZephyrError {
            XCTAssertEqual(err.code, .overrideInvalid)
            XCTAssertEqual(ZephyrKit.OverrideScriptErrorKind.from(message: err.message), .runtime, err.message)
        }
        let none = try await e.overrideScript(subscriptionId: sub.id)
        XCTAssertNil(none, "失败什么都不改")
    }

    /// 运行中设置：重写配置并热重载一次，配置里不再有被脚本删掉的节点；扩展重载失败 → 撤销、抛 core_crashed、旧脚本照旧。
    func testSetReloadsAndUndoesOnReloadFailure() async throws {
        let (e, t) = make()
        guard await e.overrideScriptSupported() else { throw XCTSkip("本构建不带脚本引擎") }
        let sub = try await e.importSubscription(source: .url, payload: "https://sub.example.com/a")
        try await e.connect()
        let r0 = t.lock.withLock { t.reloads }

        let run = try await e.setOverrideScript(subscriptionId: sub.id, source: Self.dropFirst)
        XCTAssertEqual(run?.ok, true)
        XCTAssertEqual(t.lock.withLock { t.reloads }, r0 + 1, "运行中热重载")
        var yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertFalse(yaml.contains("hk1.example"), yaml)
        let saved = try await e.overrideScript(subscriptionId: sub.id)
        XCTAssertEqual(saved, Self.dropFirst)
        let status = await e.overrideScriptStatus(subscriptionId: sub.id)
        XCTAssertEqual(status?.ok, true)

        t.lock.withLock { t.failReload = true }
        let dropTwo = "function main(config) { config.proxies = config.proxies.slice(2); return config }"
        do { _ = try await e.setOverrideScript(subscriptionId: sub.id, source: dropTwo); XCTFail("应抛") } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .coreCrashed)
        }
        let afterUndo = try await e.overrideScript(subscriptionId: sub.id)
        XCTAssertEqual(afterUndo, Self.dropFirst, "撤销回旧脚本")
        yaml = try String(contentsOf: t.configURL, encoding: .utf8)
        XCTAssertTrue(yaml.contains("hk2.example") && !yaml.contains("hk1.example"), "配置按旧脚本重写")

        t.lock.withLock { t.failReload = false }
        let cleared = try await e.setOverrideScript(subscriptionId: sub.id, source: nil)
        XCTAssertNil(cleared)
        let gone = try await e.overrideScript(subscriptionId: sub.id)
        XCTAssertNil(gone)
        XCTAssertTrue(try String(contentsOf: t.configURL, encoding: .utf8).contains("hk1.example"), "清除后回到原始正文")
    }

    func testScriptErrorMapping() {
        let e = CoreEngine.scriptError(ZephyrError(code: .ruleInputInvalid, message: #"Invalid("override_invalid: timeout: interrupted")"#))
        XCTAssertEqual(e.code, .overrideInvalid)
        XCTAssertEqual(e.message, "override_invalid: timeout: interrupted")
        let other = CoreEngine.scriptError(ZephyrError(code: .subscriptionNotFound, message: "x"))
        XCTAssertEqual(other.code, .subscriptionNotFound)
    }
}
