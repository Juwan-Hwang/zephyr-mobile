// 契约 §24 解锁检测（iOS 平台分工，§24.d / §24.e）：
// - 单节点 SOCKS5 监听开在 PacketTunnel 里（libzmihomo 只链进扩展），App 经 provider message probeOpen / probeClose 控制；
// - Rust 探测（UnlockRunner，最坏约 96 MB）在 App 进程跑，经 socks5h://user:pass@127.0.0.1:port 走该节点出口；
// - 隧道未连接时不提供（同 §14.w），抛 not_running，UI 禁用按钮并提示「连接后可检测」。
// 流程：unlockProbeDefinition → probeOpen → UnlockRunner.run → recordUnlock → probeClose（无论成败都关）。

import Foundation
import ZephyrKit

/// zm_probe_listener_open 的返回。
struct ProbeListener: Equatable, Sendable {
    var id: String
    var port: Int
    var user: String
    var pass: String

    /// `{"id","port","user","pass"}` → 监听；`{"error":"..."}` / 格式不对 → 抛（message 只进日志）。
    static func parse(_ json: String) throws -> ProbeListener {
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            throw ZephyrError(code: .internal, message: "probe listener: bad json")
        }
        if let e = obj["error"] as? String { throw ZephyrError(code: .internal, message: "probe listener: \(e)") }
        let port = (obj["port"] as? NSNumber)?.intValue ?? (obj["port"] as? String).flatMap { Int($0) }
        guard let id = obj["id"] as? String, let port, (1...65535).contains(port),
              let user = obj["user"] as? String, let pass = obj["pass"] as? String else {
            throw ZephyrError(code: .internal, message: "probe listener: missing fields")
        }
        return ProbeListener(id: id, port: port, user: user, pass: pass)
    }

    /// `socks5h://`：域名在节点出口解析（§24.b）。凭据按 URL userinfo 规则编码。
    var proxyURL: String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-._~"))
        let u = user.addingPercentEncoding(withAllowedCharacters: allowed) ?? user
        let p = pass.addingPercentEncoding(withAllowedCharacters: allowed) ?? pass
        return "socks5h://\(u):\(p)@127.0.0.1:\(port)"
    }
}

extension CoreEngine {

    /// 每项时限：0 = 核心默认 45 s（同桌面）。
    static let unlockPerCheckMs: UInt32 = 0

    /// 经该节点出口跑一次检测（只在 App 进程），部分检测时并入旧结果后 `recordUnlock`。
    func liveUnlockCheck(_ c: MobileCore, _ t: any TunnelPort, nodeId: NodeId, ids: [String]) async throws -> [ZephyrKit.UnlockResult] {
        guard await isTunnelConnected(t) else {
            throw ZephyrError(code: .notRunning, message: "unlock check needs the tunnel (§24.d)")
        }
        let def = try await run(.nodeNotFound) { try c.unlockProbeDefinition(nodeId: nodeId) }
        guard let opened = await t.probeOpen(definitionJSON: def) else {
            throw ZephyrError(code: .notRunning, message: "probeOpen: no reply from the tunnel")
        }
        let listener = try ProbeListener.parse(opened)
        let runner = UnlockRunner()
        let fresh: [UnlockResult]
        do {
            try Task.checkCancellation()
            let url = listener.proxyURL
            fresh = try await withTaskCancellationHandler {
                try await run(.nodeNotFound) { try runner.run(proxyUrl: url, ids: ids, perCheckMs: CoreEngine.unlockPerCheckMs) }
            } onCancel: {
                runner.cancel()
            }
        } catch {
            await t.probeClose(id: listener.id)
            if error is CancellationError { throw ZephyrError(code: .cancelled, message: "unlock cancelled") }
            throw error
        }
        await t.probeClose(id: listener.id)
        let merged: [UnlockResult]
        if ids.isEmpty {
            merged = fresh
        } else {
            let order = coreUnlockCatalog().map(\.id)
            let old = await runQuietUnlock { c.unlockResults(nodeId: nodeId, maxAgeMillis: 0) }
            var byId = Dictionary(old.map { ($0.id, $0) }, uniquingKeysWith: { _, b in b })
            for r in fresh { byId[r.id] = r }
            merged = order.compactMap { byId[$0] }
        }
        let now = clock()
        _ = await runQuietUnlock { c.recordUnlock(nodeId: nodeId, results: merged, nowMillis: now) }
        return merged.map(CoreEngine.unlock)
    }

    func runQuietUnlock<T: Sendable>(_ body: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { (k: CheckedContinuation<T, Never>) in
            DispatchQueue.global(qos: .userInitiated).async { k.resume(returning: body()) }
        }
    }

    // MARK: 映射

    static func unlock(_ s: UnlockSpec) -> ZephyrKit.UnlockSpec {
        ZephyrKit.UnlockSpec(id: s.id, name: s.name, category: category(s.category), surface: surface(s.surface))
    }

    static func unlock(_ r: UnlockResult) -> ZephyrKit.UnlockResult {
        ZephyrKit.UnlockResult(id: r.id, name: r.name, category: category(r.category), surface: surface(r.surface),
                               verdict: verdict(r.verdict), basis: basis(r.basis), region: r.region, reason: r.reason,
                               noteKey: r.noteKey,
                               evidence: r.evidence.map { ZephyrKit.UnlockEvidence(request: $0.request, observed: $0.observed) },
                               elapsedMs: r.elapsedMs, verifiedAt: r.verifiedAt, ruleStale: r.ruleStale)
    }

    static func verdict(_ v: UnlockVerdict) -> ZephyrKit.UnlockVerdict {
        switch v { case .available: .available; case .restricted: .restricted; case .partial: .partial; case .undetermined: .undetermined }
    }

    static func basis(_ b: UnlockBasis) -> ZephyrKit.UnlockBasis {
        switch b { case .serviceResponse: .serviceResponse; case .officialList: .officialList; case .inferred: .inferred; case .none: .unknown }
    }

    static func category(_ c: UnlockCategory) -> ZephyrKit.UnlockCategory {
        switch c { case .ai: .ai; case .streaming: .streaming }
    }

    static func surface(_ s: UnlockSurface) -> ZephyrKit.UnlockSurface {
        switch s { case .web: .web; case .app: .app; case .api: .api; case .cli: .cli; case .ide: .ide; case .stream: .stream }
    }
}

/// 文件作用域转发：CoreEngine 自己也有 `unlockCatalog()`，在类里直接写会解析成方法自身。
func coreUnlockCatalog() -> [UnlockSpec] { unlockCatalog() }
