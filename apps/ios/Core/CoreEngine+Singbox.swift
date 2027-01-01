// 契约 §27.i / §27.j / §27.k：sing-box 运行配置的 App 侧部分（iOS，B）。
//
// - 渲染在 App 进程做（扩展不链接 Rust 核心，省 NE 内存）：`singboxResources` → 平台拉正文（SingboxResources）→
//   `runtimeConfigForWith` → `files` 原子写进 sing-box 专用目录 → JSON 经 App Group 原子写给扩展。
// - App Group 里的约定（与 PacketTunnel/SingboxFiles.swift 同一份）：
//     core/config.yaml      mihomo 配置（原有）
//     core/kernel           App 写：这次配置用哪个内核（`mihomo` / `singbox`）；扩展按它分派 zm_* / zs_*
//     singbox/config.json   App 写：sing-box JSON（含控制面端口与 secret，0600）；附件与它同目录（zs_start 的 home_dir）
//     singbox/running.json  扩展写：sing-box 起来 / 重载成功后正在用的控制面 `{"tcp","secret"}`；停止或改跑 mihomo 时删掉
// - 是否可选 sing-box（§27.b）：core 带渲染器，且本构建的扩展链接了合并变体（Info.plist `ZephyrKernels` 含 singbox，
//   由构建设置 ZEPHYR_KERNELS 注入；扩展启动时再以 zs_version 非空核对，不一致按 kernel_unavailable 失败）。

import Foundation
import ZephyrKit

extension CoreEngine {

    /// 本构建的扩展是否带 sing-box（构建设置 ZEPHYR_KERNELS → Info.plist `ZephyrKernels`）。
    public static var buildHasSingbox: Bool {
        guard let v = Bundle.main.object(forInfoDictionaryKey: "ZephyrKernels") as? String else { return false }
        return v.split(separator: ",").contains { $0.trimmingCharacters(in: .whitespaces).lowercased() == "singbox" }
    }

    /// 本构建的 core 能否渲染 sing-box（§27.i `singboxRendererAvailable()`）；核心没加载为 false。
    public var isSingboxRendererAvailable: Bool { core != nil && singboxRendererAvailable() }

    /// §27.b：可选内核 = mihomo + （渲染器可用且扩展带 sing-box 时）sing-box。
    static func kernelChoices(rendererAvailable: Bool, buildHasSingbox: Bool) -> [ZephyrKit.KernelKind] {
        rendererAvailable && buildHasSingbox ? [.mihomo, .singbox] : [.mihomo]
    }

    /// 这次连接实际用的内核：设置选了 sing-box 且本构建可选才是 sing-box，否则 mihomo（§27.a：不支持时按 mihomo、保留原值）。
    func effectiveKernel(_ s: ZephyrKit.Settings?) async -> ZephyrKit.KernelKind {
        guard s?.kernel == .singbox else { return .mihomo }
        return await availableKernels().contains(.singbox) ? .singbox : .mihomo
    }

    // MARK: App Group 路径（由 mihomo 的 configURL 推出，App 与扩展同一约定）

    static func kernelMarkerURL(configURL: URL) -> URL { configURL.deletingLastPathComponent().appendingPathComponent("kernel") }
    static func singboxHome(configURL: URL) -> URL {
        configURL.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("singbox", isDirectory: true)
    }
    static func singboxConfigURL(configURL: URL) -> URL { singboxHome(configURL: configURL).appendingPathComponent("config.json") }
    static func singboxRunningURL(configURL: URL) -> URL { singboxHome(configURL: configURL).appendingPathComponent("running.json") }

    static func writeKernelMarker(_ k: ZephyrKit.KernelKind, configURL: URL) throws {
        try Data(k.rawValue.utf8).write(to: kernelMarkerURL(configURL: configURL), options: .atomic)
    }

    /// 扩展正在跑 sing-box 时的控制面（running.json）；不在跑为 nil。按文件修改时间缓存，轮询不反复解析。
    func singboxRunningEndpoint() -> ClashEndpoint? {
        guard let t = tunnel else { return nil }
        return RunningEndpointCache.shared.read(CoreEngine.singboxRunningURL(configURL: t.configURL))
    }

    /// 扩展起 sing-box 需要的全部内容（§27.d：clash_api 只听 loopback TCP，Bearer secret 每次渲染都换新）。
    public struct SingboxTunnelConfig: Sendable, Equatable {
        /// `zs_start` / `zs_reload` 的 JSON。
        public var json: String
        /// `"127.0.0.1:<port>"`。
        public var controller: String
        /// 32 位小写 hex。
        public var secret: String
        /// 写进 home 的附件（相对路径）。
        public var files: [String]
        /// §27.e ①：被剔除的节点名（节点页灰显用）。
        public var dropped: [String]
        /// §27.j / §27.k：显式改写说明（DNS 单上游、real-ip 等），进日志。
        public var notes: [String]
    }

    /// 当前（第一个）订阅 + 设置 → sing-box 配置；`cfg.files` 已原子写进 `home`。
    /// `home`：sing-box 专用且持久的目录（`zs_start` 的 home_dir，§27.i），不与 mihomo 的内核目录共用。
    func singboxTunnelConfig(home: URL, controllerSocket: String,
                             resources: SingboxResources,
                             fetch: @escaping @Sendable (URL, UInt64) async throws -> Data = SingboxResources.httpFetch) async throws -> SingboxTunnelConfig {
        guard let c = core else { throw ZephyrError(code: .notRunning, message: "core unavailable") }
        guard let id = try await run(.subscriptionNotFound, { c.subscriptions() }).first?.id else {
            throw ZephyrError(code: .subscriptionNotFound, message: "no subscription imported yet")
        }
        let s = await currentSettings()
        var modeIterator = connectionState().makeAsyncIterator()
        let mode = await modeIterator.next()?.mode ?? .rule
        // §27.i ①：kernelHome 对 sing-box 无意义（不读 GeoSite.dat），core 也会当作 null。
        var options = CoreEngine.runtimeOptions(settings: s, mode: mode, controllerSocket: controllerSocket,
                                                credentialDefaults: credentialDefaults)
        options.kernel = .singbox
        let opts = options
        let list = try await kernelCall { try c.singboxResources(subscriptionId: id, options: opts) }
        let bodies = try await resources.gather(list, fetch: fetch)
        let cfg = try await kernelCall { try c.runtimeConfigForWith(subscriptionId: id, options: opts, resources: bodies) }
        guard cfg.kernel == .singbox, let tcp = cfg.controller.tcp, let secret = cfg.controller.secret, !secret.isEmpty else {
            throw ZephyrError(code: .internal, message: "sing-box config without tcp controller")
        }
        try SingboxResources.writeFiles(home: home, files: cfg.files)
        if !cfg.notes.isEmpty { appLog(.info, "sing-box config notes: \(cfg.notes.joined(separator: "; "))") }
        if !cfg.dropped.isEmpty { appLog(.info, "sing-box dropped \(cfg.dropped.count) unsupported node(s)") }
        return SingboxTunnelConfig(json: cfg.text, controller: tcp, secret: secret,
                                   files: cfg.files.map(\.relativePath), dropped: cfg.dropped.map(\.name), notes: cfg.notes)
    }

    /// 生成并原子写给扩展：附件与 `configURL`（如 App Group/singbox/config.json）同目录；先写附件、后写 JSON（§27.j ④）。
    /// JSON 里有控制面 secret：文件仅本机可读。
    @discardableResult
    /// `shouldCommit` 在写 JSON 前再问一次：已有更新的写入开始 → 抛 `StaleConfigWrite`，不落盘。
    func writeSingboxTunnelConfig(to configURL: URL, controllerSocket: String, resources: SingboxResources,
                                  fetch: @escaping @Sendable (URL, UInt64) async throws -> Data = SingboxResources.httpFetch,
                                  shouldCommit: @Sendable () -> Bool = { true }) async throws -> SingboxTunnelConfig {
        let home = configURL.deletingLastPathComponent()
        let cfg = try await singboxTunnelConfig(home: home, controllerSocket: controllerSocket, resources: resources, fetch: fetch)
        try Task.checkCancellation()
        guard shouldCommit() else { throw StaleConfigWrite() }
        try Data(cfg.json.utf8).write(to: configURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configURL.path)
        return cfg
    }

    /// 从 sing-box JSON 读控制面：`experimental.clash_api.external_controller` 与 `secret`（§27.d）。读不到为 nil。
    public static func singboxController(configJSON: String) -> (tcp: String, secret: String)? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(configJSON.utf8)) as? [String: Any],
              let api = (root["experimental"] as? [String: Any])?["clash_api"] as? [String: Any],
              let tcp = api["external_controller"] as? String, !tcp.isEmpty,
              let secret = api["secret"] as? String, !secret.isEmpty else { return nil }
        return (tcp, secret)
    }

    /// §29.c 比较用：去掉每次都会换的 secret，键排序后的 JSON；不是合法 JSON 为 nil。
    static func singboxComparable(_ json: String) -> String? {
        guard var root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return nil }
        if var exp = root["experimental"] as? [String: Any], var api = exp["clash_api"] as? [String: Any] {
            api["secret"] = ""
            exp["clash_api"] = api
            root["experimental"] = exp
        }
        guard let d = try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys]) else { return nil }
        return String(decoding: d, as: UTF8.self)
    }

    /// §27.a：改了内核 = 停当前内核再用新配置起（不热切换）。未连接只重写配置，下次连接生效。
    /// 停不下来、新配置渲染失败（如 kernel_unsupported）或起不来都抛给调用方。
    func reconnectForKernelChange(_ t: any TunnelPort) async throws {
        let st = await t.currentStatus()
        guard st == .connected || st == .connecting else {
            try await writeTunnelConfig(to: t.configURL, controllerSocket: t.controllerSocketPath)
            return
        }
        // 先渲染新配置：渲染不了就不动现有连接。
        try await writeTunnelConfig(to: t.configURL, controllerSocket: t.controllerSocketPath)
        appLog(.info, "kernel changed: reconnecting")
        try await t.stop()
        var stopped = false
        for _ in 0..<40 {
            if await t.currentStatus() == .disconnected { stopped = true; break }
            try? await Task.sleep(nanoseconds: 250_000_000)
        }
        guard stopped else { throw ZephyrError(code: .internal, message: "tunnel did not stop for kernel change") }
        try await liveConnect(t)
    }

    /// §27.i ⑤：`kernel_unsupported` / `kernel_unavailable` 在 `MobileError.Invalid` 的消息里，按子串映射成 §27.f 的 ErrorCode。
    func kernelCall<T: Sendable>(_ body: @escaping @Sendable () throws -> T) async throws -> T {
        do { return try await run(.subscriptionInvalid, body) } catch let e as ZephyrError {
            throw CoreEngine.kernelError(e)
        }
    }

    static func kernelError(_ e: ZephyrError) -> ZephyrError {
        if e.message.contains("kernel_unsupported") { return ZephyrError(code: .kernelUnsupported, message: e.message) }
        if e.message.contains("kernel_unavailable") { return ZephyrError(code: .kernelUnavailable, message: e.message) }
        return e
    }
}

/// running.json 的小缓存（修改时间不变就复用）。
final class RunningEndpointCache: @unchecked Sendable {
    static let shared = RunningEndpointCache()
    private let lock = NSLock()
    private var path = ""
    private var stamp: Date?
    private var value: ClashEndpoint?

    func read(_ url: URL) -> ClashEndpoint? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        guard let mtime = attrs?[.modificationDate] as? Date else {
            lock.withLock { path = url.path; stamp = nil; value = nil }
            return nil
        }
        if let hit = lock.withLock({ path == url.path && stamp == mtime ? value : nil }) { return hit }
        let v = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(ClashEndpoint.self, from: $0) }
            .flatMap { $0.tcp.isEmpty || $0.secret.isEmpty ? nil : $0 }
        lock.withLock { path = url.path; stamp = mtime; value = v }
        return v
    }
}

/// 渲染期间已有更新的 writeTunnelConfig 开始：本次结果作废（不是错误，调用方静默返回）。
struct StaleConfigWrite: Error {}
