// 契约 §27.i / §27.j / §27.k：sing-box 运行配置的 App 侧部分（iOS，B）。
//
// - 渲染在 App 进程做（扩展不链接 Rust 核心，省 NE 内存）：`singboxResources` → 平台拉正文（SingboxResources）→
//   `runtimeConfigForWith` → `files` 原子写进 sing-box 专用目录 → JSON 经 App Group 原子写给扩展。控制面（127.0.0.1 端口 + secret）
//   就在这份 JSON 的 `experimental.clash_api` 里，App 与扩展都从它读（`singboxController(configJSON:)`），不另写文件，两者不会错开。
// - **门控**（§27.b / #207）：PacketTunnel 内存实测通过、扩展链接合并变体（tools/build-mihomo.sh 目前对 ios + sing-box 直接报错）、
//   mihomo-mobile 的 `zs_set_platform` 支持 iOS utun fd（目前只走 Linux TUNGETIFF）之前，`singboxGateOpen == false`，
//   `availableKernels()` 只有 mihomo，连接路径不调这里。

import Foundation
import ZephyrKit

extension CoreEngine {

    /// PacketTunnel 内存门控（§27.b）。实测通过、扩展带上 sing-box 之后才改成 true。
    public static let singboxGateOpen = false

    /// 本构建的 core 能否渲染 sing-box（§27.i `singboxRendererAvailable()`）；核心没加载为 false。
    public var isSingboxRendererAvailable: Bool { core != nil && singboxRendererAvailable() }

    /// §27.b：可选内核 = mihomo + （渲染器可用且门控已开时）sing-box。
    static func availableKernels(rendererAvailable: Bool, gateOpen: Bool) -> [KernelKind] {
        rendererAvailable && gateOpen ? [.mihomo, .singbox] : [.mihomo]
    }

    public func availableKernels() -> [KernelKind] {
        CoreEngine.availableKernels(rendererAvailable: isSingboxRendererAvailable, gateOpen: CoreEngine.singboxGateOpen)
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
    func writeSingboxTunnelConfig(to configURL: URL, controllerSocket: String, resources: SingboxResources,
                                  fetch: @escaping @Sendable (URL, UInt64) async throws -> Data = SingboxResources.httpFetch) async throws -> SingboxTunnelConfig {
        let home = configURL.deletingLastPathComponent()
        let cfg = try await singboxTunnelConfig(home: home, controllerSocket: controllerSocket, resources: resources, fetch: fetch)
        try Task.checkCancellation()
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
