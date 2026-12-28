// 契约 §26 Mock：支持脚本；试运行 / 设置返回固定成功记录（§26.g 允许），源码里含 `throw` 时按 runtime 失败，
// 不含 `main` 时按 bad_return 失败，便于预览与单测走到失败分支。不执行 JS，不改节点。

import Foundation
import ZephyrKit

extension MockEngine {
    public func overrideScriptSupported() async -> Bool { true }

    public func overrideScript(subscriptionId: String) async throws -> String? {
        try requireSub(subscriptionId)
        return withState { $0.overrideScripts[subscriptionId] }
    }

    public func overrideScriptStatus(subscriptionId: String) async -> OverrideScriptRun? {
        guard let src = withState({ $0.overrideScripts[subscriptionId] }) else { return nil }
        return mockRun(src, subscriptionId: subscriptionId, test: false)
    }

    public func testOverrideScript(subscriptionId: String, source: String) async throws -> OverrideScriptRun {
        try requireSub(subscriptionId)
        return mockRun(source, subscriptionId: subscriptionId, test: true)
    }

    public func setOverrideScript(subscriptionId: String, source: String?) async throws -> OverrideScriptRun? {
        try requireSub(subscriptionId)
        guard let source, !source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            withState { _ = $0.overrideScripts.removeValue(forKey: subscriptionId) }
            return nil
        }
        let run = mockRun(source, subscriptionId: subscriptionId, test: false)
        guard run.ok else {
            throw ZephyrError(code: .overrideInvalid, message: "override_invalid: \(run.error?.rawValue ?? "runtime"): \(run.message ?? "")")
        }
        withState { $0.overrideScripts[subscriptionId] = source }
        log(.info, "覆写脚本已保存 \(subscriptionId)")
        return run
    }

    func mockRun(_ source: String, subscriptionId: String, test: Bool) -> OverrideScriptRun {
        let nodes = withState { s in s.subscriptions.first { $0.id == subscriptionId }?.nodeCount } ?? 0
        if !source.contains("main") {
            return OverrideScriptRun(ok: false, error: .badReturn, message: "main is not defined", durationMs: 3)
        }
        if source.contains("throw") {
            return OverrideScriptRun(ok: false, error: .runtime, message: "Error: thrown by script",
                                     logs: [OverrideScriptLog(level: "info", message: "start")], durationMs: 5)
        }
        return OverrideScriptRun(ok: true, logs: [OverrideScriptLog(level: "info", message: "main(config) ok")],
                                 ignoredKeys: source.contains("dns") ? ["dns"] : [], durationMs: 12, nodeCount: nodes,
                                 diff: SubscriptionDiff(addedNodes: 0, removedNodes: 0, ruleChanges: 0, overridesKept: true, scenesRetested: false),
                                 outputYaml: test ? "proxies: []\n" : nil)
    }
}
