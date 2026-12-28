// 契约 §24 Mock：固定样本 5 条；未连接 → not_running；部分检测并入旧结果、按目录顺序。

import XCTest
import ZephyrKit
@testable import ZephyrMock

final class UnlockMockTests: XCTestCase {
    func testFixtureAndMerge() async throws {
        let e = MockEngine(seed: 0, clock: .frozen941, startConnected: true)
        let catalog = await e.unlockCatalog()
        XCTAssertEqual(catalog.map(\.id), ["openai_api", "claude", "netflix", "codex", "gemini"])
        let node: NodeId = 100_000_000
        let emptyBefore = await e.unlockResults(nodeId: node)
        XCTAssertTrue(emptyBefore.isEmpty)
        let part = try await e.runUnlockCheck(nodeId: node, ids: ["gemini"])
        XCTAssertEqual(part.map(\.id), ["gemini"])
        let more = try await e.runUnlockCheck(nodeId: node, ids: ["claude"])
        XCTAssertEqual(more.map(\.id), ["claude", "gemini"])
        XCTAssertEqual(more.first?.verdict, .restricted)
        let all = try await e.runUnlockCheck(nodeId: node, ids: [])
        XCTAssertEqual(all.count, 5)
        XCTAssertEqual(all[3].basis, .inferred)
        XCTAssertTrue(all[3].ruleStale)
    }

    func testNeedsConnection() async {
        let e = MockEngine(seed: 0, clock: .frozen941, startConnected: false)
        do { _ = try await e.runUnlockCheck(nodeId: 100_000_000, ids: []); XCTFail() } catch let err as ZephyrError {
            XCTAssertEqual(err.code, .notRunning)
        } catch { XCTFail("\(error)") }
    }
}
