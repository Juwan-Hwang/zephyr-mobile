// 契约 v0.19 §27.j 的平台部分（sing-box）：拉取 `singboxResources` 列出的外部正文，把 `RuntimeConfig.files` 写进内核目录。
// 除了注入的 `fetch` 与文件系统外是纯逻辑，单测覆盖（CoreTests/SingboxResourcesTests）。
// 资源地址可能带订阅 token：只交给 `fetch`，不进日志；日志只用 `KernelResource.key`。与 Android #416 `SingboxResources.kt` 同规则。

import Foundation
import ZephyrKit

final class SingboxResources: @unchecked Sendable {
    private struct Entry { let bytes: Data; let at: Date }

    private let lock = NSLock()
    private var cache: [String: Entry] = [:]
    private let clock: @Sendable () -> Date

    init(clock: @escaping @Sendable () -> Date = { Date() }) { self.clock = clock }

    /// core 把全部正文合计限制在 128 MiB；没有 `size-limit` 的单项用同一上限。
    static let defaultMaxBytes: UInt64 = 128 * 1024 * 1024
    /// 订阅写的 interval 再大，缓存也最多复用 30 天。
    static let maxIntervalSecs: UInt64 = 30 * 86_400

    /// 每项一份正文，按输入顺序。缓存未过 `intervalSecs` 直接复用、不发请求；否则先拉 `mirrorUrl`，失败再拉 `url`，超 `maxBytes` 丢弃。
    /// 都拉不到时用过期缓存；也没有缓存就不给这一项，由 core 报缺哪个 key（不含地址）。
    func gather(_ list: [KernelResource],
                fetch: @Sendable (URL, UInt64) async throws -> Data) async -> [KernelResourceBody] {
        var out: [KernelResourceBody] = []
        out.reserveCapacity(list.count)
        for r in list {
            let now = clock()
            let hit = lock.withLock { cache[r.key] }
            let limit = (r.maxBytes ?? 0) > 0 ? r.maxBytes! : Self.defaultMaxBytes
            let ttl = TimeInterval(min(r.intervalSecs, Self.maxIntervalSecs))
            if let hit, now.timeIntervalSince(hit.at) < ttl, UInt64(hit.bytes.count) <= limit {
                out.append(KernelResourceBody(key: r.key, bytes: hit.bytes))
                continue
            }
            if let body = await Self.fetchOne(r, limit: limit, fetch: fetch) {
                lock.withLock { cache[r.key] = Entry(bytes: body, at: now) }
                out.append(KernelResourceBody(key: r.key, bytes: body))
            } else if let hit, UInt64(hit.bytes.count) <= limit {
                out.append(KernelResourceBody(key: r.key, bytes: hit.bytes))
            }
        }
        return out
    }

    private static func fetchOne(_ r: KernelResource, limit: UInt64,
                                 fetch: @Sendable (URL, UInt64) async throws -> Data) async -> Data? {
        var urls: [String] = []
        if let m = r.mirrorUrl, !m.trimmingCharacters(in: .whitespaces).isEmpty { urls.append(m) }
        if !urls.contains(r.url) { urls.append(r.url) }
        for s in urls {
            guard let u = URL(string: s) else { continue }
            guard let b = try? await fetch(u, limit) else { continue }
            if UInt64(b.count) <= limit { return b }
        }
        return nil
    }

    /// `relativePath` 必须留在内核目录里：非空、不以 `/` 开头、无 `.` / `..` / 空段、无反斜杠与 NUL。
    static func safePath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("\\"), !rel.contains("\u{0}") else { return false }
        return rel.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// 逐个写到 `<home>/<relativePath>`（临时名 + 原子替换，运行中的 sing-box 不会读到半个规则集）。
    /// 任何一个路径不安全 → 整体失败，什么都不写。
    static func writeFiles(home: URL, files: [KernelFile]) throws {
        if files.contains(where: { !safePath($0.relativePath) }) {
            throw ZephyrError(code: .internal, message: "kernel files: unsafe path")
        }
        let fm = FileManager.default
        try fm.createDirectory(at: home, withIntermediateDirectories: true)
        for f in files {
            let dest = home.appendingPathComponent(f.relativePath)
            try fm.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try f.bytes.write(to: dest, options: .atomic)
        }
    }

    /// 默认拉取：直连（内核还没起来），原样字节（不解压、不转码），超过 `maxBytes` 直接失败。
    static let httpFetch: @Sendable (URL, UInt64) async throws -> Data = { url, maxBytes in
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("clash.meta/zephyr-mobile", forHTTPHeaderField: "User-Agent")
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ZephyrError(code: .subscriptionFetchFailed, message: "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        guard UInt64(data.count) <= maxBytes else {
            throw ZephyrError(code: .subscriptionFetchFailed, message: "over size limit")
        }
        return data
    }
}
