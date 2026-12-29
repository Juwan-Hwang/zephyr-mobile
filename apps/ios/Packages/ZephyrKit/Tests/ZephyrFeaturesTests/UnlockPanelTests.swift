// 契约 §24 解锁检测面板：按钮状态、未连接禁用、状态文字（不只靠颜色）、推断 / 规则过期标注、noteKey 只认已知键。

import XCTest
import ZephyrKit
import ZephyrMock
@testable import ZephyrFeatures

@MainActor
final class UnlockPanelTests: XCTestCase {
    func testPhase() {
        XCTAssertEqual(UnlockPhase(connected: false, running: false, hasResults: false), .needsConnection)
        XCTAssertEqual(UnlockPhase(connected: false, running: false, hasResults: true), .needsConnection)
        XCTAssertEqual(UnlockPhase(connected: true, running: false, hasResults: false), .idle)
        XCTAssertEqual(UnlockPhase(connected: true, running: false, hasResults: true), .done)
        XCTAssertEqual(UnlockPhase(connected: true, running: true, hasResults: false), .running)
    }

    func testTextsAndSubtitle() {
        XCTAssertEqual(UnlockText.verdict(.available), "可用")
        XCTAssertEqual(UnlockText.verdict(.restricted), "官方拒绝")
        XCTAssertEqual(UnlockText.verdict(.partial), "有限制")
        XCTAssertEqual(UnlockText.verdict(.undetermined), "待定")
        let codex = MockEngine.unlockFixture[3]
        XCTAssertEqual(UnlockText.subtitle(codex), "JP · 推断 · 检测规则可能已过时")
        // 常见原因给短标签（与 Android unlockReasonRes 同规则）；官方拒绝的原因是服务自己的代码，不给标签。
        XCTAssertEqual(UnlockText.subtitle(MockEngine.unlockFixture[2]), "US · 仅自制剧")
        XCTAssertEqual(UnlockText.subtitle(MockEngine.unlockFixture[4]), "人机验证拦截")
        XCTAssertNil(UnlockText.reason(MockEngine.unlockFixture[1]))
        XCTAssertEqual(UnlockText.group(.ai), "AI 对话")
        XCTAssertNotNil(UnlockText.note("codex_inherits_api"))
        XCTAssertNil(UnlockText.note("no_such_key"))
        XCTAssertNil(UnlockText.note(nil))
    }

    func testModelRunsAgainstMock() async {
        let engine = MockEngine(seed: 0, clock: .frozen941, startConnected: true)
        let model = UnlockPanelModel(engine: engine, nodeId: 100_000_000)
        await model.load()
        XCTAssertEqual(model.catalog.count, 5)
        XCTAssertTrue(model.results.isEmpty)
        let watch = Task { await model.watchConnection() }
        defer { watch.cancel() }
        let deadline = Date().addingTimeInterval(5)
        while !model.connected, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.phase, .idle)
        model.start()
        while model.running, Date() < deadline { try? await Task.sleep(nanoseconds: 20_000_000) }
        XCTAssertEqual(model.results.map(\.id), ["openai_api", "claude", "netflix", "codex", "gemini"])
        XCTAssertEqual(model.phase, .done)
        XCTAssertNil(model.failure)
    }
}
