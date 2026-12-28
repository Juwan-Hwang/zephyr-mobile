// 契约 §26 覆写脚本编辑器模型（MockEngine）：保存前先试运行，试运行失败不保存；成功保存后可清除；错误文案按类别。

import XCTest
import ZephyrKit
import ZephyrMock
@testable import ZephyrFeatures

@MainActor
final class OverrideScriptModelTests: XCTestCase {
    private func make() async -> OverrideScriptModel {
        let engine = MockEngine(seed: 0, clock: .frozen941)
        var subs: [Subscription] = []
        for await list in engine.subscriptions() { subs = list; break }
        return OverrideScriptModel(engine: engine, subscription: subs[0])
    }

    func testSaveRunsTestFirstAndRefusesFailingScript() async {
        let m = await make()
        await m.load()
        XCTAssertTrue(m.isFirstEnable)
        XCTAssertEqual(m.source, OverrideScriptModel.template)
        XCTAssertFalse(m.canSave, "没改动不能保存")

        m.source = "function main(c) { throw new Error('x') }"
        await m.save()
        XCTAssertNil(m.saved, "试运行失败不保存")
        XCTAssertEqual(m.lastRun?.ok, false)
        XCTAssertEqual(m.lastRun?.error, .runtime)

        m.source = "function main(config) { return config }"
        await m.save()
        XCTAssertEqual(m.saved, true)
        XCTAssertEqual(m.lastRun?.ok, true)
        XCTAssertFalse(m.hasChanges)

        let again = OverrideScriptModel(engine: m.engine, subscription: m.subscription)
        await again.load()
        XCTAssertFalse(again.isFirstEnable)
        await again.clear()
        XCTAssertEqual(again.saved, false)
    }

    func testErrorTextsPerKind() {
        XCTAssertEqual(Set(OverrideScriptErrorKind.allCases.map(OverrideScriptText.error)).count, OverrideScriptErrorKind.allCases.count)
        let e = ZephyrError(code: .overrideInvalid, message: "override_invalid: timeout: interrupted")
        XCTAssertEqual(e.userMessage, OverrideScriptText.error(.timeout))
    }

    func testSubscriptionsModelSeesSupport() async {
        let engine = MockEngine(seed: 0, clock: .frozen941)
        let model = SubscriptionsModel(engine: engine, now: { MockClock.prototypeMillis })
        let task = Task { await model.start() }
        defer { task.cancel() }
        let deadline = Date().addingTimeInterval(5)
        while !model.loaded, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertTrue(model.scriptSupported)
        XCTAssertTrue(model.scriptSkipped.isEmpty)
    }
}
