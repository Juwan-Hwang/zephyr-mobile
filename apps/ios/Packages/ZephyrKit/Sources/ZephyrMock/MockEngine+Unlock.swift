// 契约 §24 Mock：固定返回桌面共享样本 crates/unlock/tests/fixtures/contract/check-results.json 的 5 条（§24.a 允许），
// 与种子、节点无关；只在已连接时可检测（iOS 第一期，§24.d）。

import Foundation
import ZephyrKit

extension MockEngine {
    /// 样本 5 条，顺序即目录顺序。
    public static let unlockFixture: [UnlockResult] = [
        UnlockResult(id: "openai_api", name: "OpenAI API", category: .ai, surface: .api, verdict: .available,
                     basis: .serviceResponse, region: "JP",
                     evidence: [UnlockEvidence(request: "GET api.openai.com/cdn-cgi/trace", observed: "ip=2001:db8:1::1 loc=JP warp=off"),
                                UnlockEvidence(request: "GET api.openai.com/v1/models", observed: #"401 {"error":{"type":"invalid_request_error"}}"#)],
                     elapsedMs: 812, verifiedAt: "2026-12-15"),
        UnlockResult(id: "claude", name: "Claude", category: .ai, surface: .web, verdict: .restricted,
                     basis: .serviceResponse, region: "HK", reason: "app-unavailable-in-region",
                     evidence: [UnlockEvidence(request: "GET claude.ai/",
                                               observed: "302 location=https://claude.ai/app-unavailable-in-region cf-mitigated=-")],
                     elapsedMs: 640, verifiedAt: "2026-12-15"),
        UnlockResult(id: "netflix", name: "Netflix", category: .streaming, surface: .stream, verdict: .partial,
                     basis: .serviceResponse, region: "US", reason: "originals_only", elapsedMs: 2310, verifiedAt: "2026-12-15"),
        UnlockResult(id: "codex", name: "Codex CLI", category: .ai, surface: .cli, verdict: .available,
                     basis: .inferred, region: "JP", noteKey: "codex_inherits_api", elapsedMs: 790, verifiedAt: "2026-12-15",
                     ruleStale: true),
        UnlockResult(id: "gemini", name: "Gemini", category: .ai, surface: .web, verdict: .undetermined,
                     basis: .unknown, reason: "google_sorry",
                     evidence: [UnlockEvidence(request: "GET gemini.google.com/app", observed: "302 → google.com/sorry")],
                     elapsedMs: 1500, verifiedAt: "2026-12-15"),
    ]

    public func unlockCatalog() async -> [UnlockSpec] {
        Self.unlockFixture.map { UnlockSpec(id: $0.id, name: $0.name, category: $0.category, surface: $0.surface) }
    }

    public func unlockResults(nodeId: NodeId) async -> [UnlockResult] {
        withState { $0.unlock[nodeId] ?? [] }
    }

    public func runUnlockCheck(nodeId: NodeId, ids: [String]) async throws -> [UnlockResult] {
        guard resolve(nodeId) != nil else { throw ZephyrError(code: .nodeNotFound, message: "node \(nodeId)") }
        guard withState({ $0.connection.status == .connected }) else {
            throw ZephyrError(code: .notRunning, message: "unlock needs the tunnel")
        }
        await clock.sleep(ms: 1500)
        try Task.checkCancellation()
        let fresh = ids.isEmpty ? Self.unlockFixture : Self.unlockFixture.filter { ids.contains($0.id) }
        let order = Self.unlockFixture.map(\.id)
        return withState { s in
            let merged = UnlockResult.merging(s.unlock[nodeId] ?? [], with: fresh, order: order)
            s.unlock[nodeId] = merged
            return merged
        }
    }
}
