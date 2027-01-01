// 契约 §27：扩展这一侧的 sing-box 约定（与 Core/CoreEngine+Singbox.swift 同一份）：
//     App Group/core/kernel           App 写：`mihomo` / `singbox`，扩展按它分派 zm_* / zs_*
//     App Group/singbox/config.json   App 写：sing-box JSON（含控制面端口与 secret）；附件与它同目录 = zs_start 的 home_dir
//     App Group/singbox/running.json  扩展写：起来 / 重载成功后正在用的控制面 `{"tcp","secret"}`；停止或改跑 mihomo 时删掉
// sing-box 的 clash_api 只听 loopback TCP（§27.d）：模式切换、网络变化后的 closeAll 经这里的小客户端。

import Foundation

enum SingboxFiles {
    static func markerURL(core: URL = AppGroup.coreDirectory) -> URL { core.appendingPathComponent("kernel") }
    static var home: URL { AppGroup.containerURL.appendingPathComponent("singbox", isDirectory: true) }
    static var configURL: URL { home.appendingPathComponent("config.json") }
    static var runningURL: URL { home.appendingPathComponent("running.json") }

    /// App 这次写的配置用哪个内核；没有标记（旧版本 App 写的配置）= mihomo。
    static func wantsSingbox(core: URL = AppGroup.coreDirectory) -> Bool {
        guard let raw = try? String(contentsOf: markerURL(core: core), encoding: .utf8) else { return false }
        return raw.trimmingCharacters(in: .whitespacesAndNewlines) == "singbox"
    }

    struct Endpoint: Codable, Equatable, Sendable {
        var tcp: String
        var secret: String
    }

    /// `experimental.clash_api.external_controller` + `secret`；缺任何一项为 nil。
    static func endpoint(configJSON: String) -> Endpoint? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(configJSON.utf8)) as? [String: Any],
              let api = (root["experimental"] as? [String: Any])?["clash_api"] as? [String: Any],
              let tcp = api["external_controller"] as? String, !tcp.isEmpty,
              let secret = api["secret"] as? String, !secret.isEmpty else { return nil }
        return Endpoint(tcp: tcp, secret: secret)
    }

    /// `experimental.clash_api.default_mode`（App 渲染时的模式）；没有为 nil。
    static func defaultMode(configJSON: String) -> String? {
        guard let root = try? JSONSerialization.jsonObject(with: Data(configJSON.utf8)) as? [String: Any] else { return nil }
        return ((root["experimental"] as? [String: Any])?["clash_api"] as? [String: Any])?["default_mode"] as? String
    }

    static func publishRunning(_ e: Endpoint, to url: URL = runningURL) {
        guard let d = try? JSONEncoder().encode(e) else { return }
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? d.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    static func clearRunning(at url: URL = runningURL) { try? FileManager.default.removeItem(at: url) }

    /// 阻塞的 clash_api 调用（Bearer），2xx 为 true。不要在主线程调用。
    @discardableResult
    static func request(_ e: Endpoint, method: String, path: String, body: [String: String]? = nil, timeout: TimeInterval = 3) -> Bool {
        guard let url = URL(string: "http://\(e.tcp)\(path)") else { return false }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(e.secret)", forHTTPHeaderField: "Authorization")
        if let body, let d = try? JSONSerialization.data(withJSONObject: body) {
            req.httpBody = d
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let ok = OKBox()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { _, resp, _ in
            ok.set(((resp as? HTTPURLResponse)?.statusCode).map { (200..<300).contains($0) } ?? false)
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + timeout + 1)
        return ok.get()
    }

    static func setMode(_ e: Endpoint, _ mode: String) -> Bool { request(e, method: "PATCH", path: "/configs", body: ["mode": mode]) }
    static func closeAll(_ e: Endpoint) -> Bool { request(e, method: "DELETE", path: "/connections") }

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: cfg)
    }()

    private final class OKBox: @unchecked Sendable {
        private let lock = NSLock()
        private var v = false
        func set(_ x: Bool) { lock.withLock { v = x } }
        func get() -> Bool { lock.withLock { v } }
    }
}
