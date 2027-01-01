// 契约 v0.19 §27.j 的平台部分（sing-box）：拉取 `singboxResources` 列出的外部正文，把 `RuntimeConfig.files` 写进内核目录。
// 除了注入的 `fetch` 与文件系统外是纯逻辑，单测覆盖（CoreTests/SingboxTests）。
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

    typealias Fetch = @Sendable (URL, UInt64) async throws -> Data

    /// 每项一份正文，按输入顺序。缓存未过 `intervalSecs` 直接复用、不发请求；否则并发拉取：先 `mirrorUrl`，失败再 `url`，超 `maxBytes` 丢弃。
    /// 都拉不到时用过期缓存；也没有缓存就不给这一项，由 core 报缺哪个 key（不含地址）。合计超过 128 MiB 的部分不交回（core 同样会拒）。
    /// 调用方取消 → 抛 `CancellationError`，不拿过期缓存凑数。缓存只留本次列表里的 key。
    func gather(_ list: [KernelResource], fetch: @escaping Fetch) async throws -> [KernelResourceBody] {
        let start = clock()
        let snapshot = lock.withLock { cache }
        var picked = [Data?](repeating: nil, count: list.count)
        var fresh: [Int: Data] = [:]
        try await withThrowingTaskGroup(of: (Int, Data?).self) { group in
            for (i, r) in list.enumerated() {
                let limit = Self.limit(r)
                if let hit = snapshot[r.key], start.timeIntervalSince(hit.at) < Self.ttl(r), UInt64(hit.bytes.count) <= limit {
                    picked[i] = hit.bytes
                    continue
                }
                group.addTask { (i, try await Self.fetchOne(r, limit: limit, fetch: fetch)) }
            }
            for try await (i, body) in group {
                if let body { picked[i] = body; fresh[i] = body }
            }
        }
        try Task.checkCancellation()
        var out: [KernelResourceBody] = []
        var total: UInt64 = 0
        for (i, r) in list.enumerated() {
            let stale = snapshot[r.key].map(\.bytes).flatMap { UInt64($0.count) <= Self.limit(r) ? $0 : nil }
            guard let body = picked[i] ?? stale else { continue }
            guard total + UInt64(body.count) <= Self.defaultMaxBytes else { continue }
            total += UInt64(body.count)
            out.append(KernelResourceBody(key: r.key, bytes: body))
        }
        let keys = Set(list.map(\.key))
        lock.withLock {
            for (i, body) in fresh {
                let k = list[i].key
                // 并发的两次 gather：只让更晚开始的那次覆盖
                if let old = cache[k], old.at > start { continue }
                cache[k] = Entry(bytes: body, at: start)
            }
            cache = cache.filter { keys.contains($0.key) }
        }
        return out
    }

    private static func limit(_ r: KernelResource) -> UInt64 {
        if let m = r.maxBytes, m > 0 { return min(m, defaultMaxBytes) }
        return defaultMaxBytes
    }

    private static func ttl(_ r: KernelResource) -> TimeInterval { TimeInterval(min(r.intervalSecs, maxIntervalSecs)) }

    private static func fetchOne(_ r: KernelResource, limit: UInt64, fetch: Fetch) async throws -> Data? {
        var urls: [String] = []
        if let m = r.mirrorUrl, !m.trimmingCharacters(in: .whitespaces).isEmpty { urls.append(m) }
        if !urls.contains(r.url) { urls.append(r.url) }
        for s in urls {
            try Task.checkCancellation()
            guard let u = httpURL(s) else { continue }
            do {
                let b = try await fetch(u, limit)
                if UInt64(b.count) <= limit { return b }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                continue
            }
        }
        return nil
    }

    /// 只拉 http / https（订阅里别的 scheme，如 file:，一律不碰）。
    static func httpURL(_ s: String) -> URL? {
        guard let u = URL(string: s), let scheme = u.scheme?.lowercased(), scheme == "https" || scheme == "http", u.host != nil else { return nil }
        return u
    }

    /// `relativePath` 必须留在内核目录里：非空、不以 `/` 开头、无 `.` / `..` / 空段、无反斜杠与 NUL。
    static func safePath(_ rel: String) -> Bool {
        guard !rel.isEmpty, !rel.hasPrefix("/"), !rel.contains("\\"), !rel.contains("\u{0}") else { return false }
        return rel.split(separator: "/", omittingEmptySubsequences: false).allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// 逐个写到 `<home>/<relativePath>`（临时名 + 原子替换，运行中的 sing-box 不会读到半个规则集）。
    /// 文件名由地址与正文摘要派生（§27.j），同名即同内容，所以中途失败也不会让同名文件换成别的版本。
    /// 任何一个路径不安全 → 整体失败，什么都不写。旧附件由扩展在成功启动后清理（§27.j ④，门控开了再接）。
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

    /// 默认拉取：直连（内核还没起来），原样字节（不解压、不转码）。边读边计数，超过 `maxBytes` 立即中止，不先把整个正文读进内存。
    static let httpFetch: Fetch = { url, maxBytes in
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 30)
        req.setValue("clash.meta/zephyr-mobile", forHTTPHeaderField: "User-Agent")
        let (bytes, resp) = try await URLSession.shared.bytes(for: req)
        guard let http = resp as? HTTPURLResponse, (200..<300).contains(http.statusCode) else {
            throw ZephyrError(code: .subscriptionFetchFailed, message: "HTTP \((resp as? HTTPURLResponse)?.statusCode ?? -1)")
        }
        if http.expectedContentLength > 0, UInt64(http.expectedContentLength) > maxBytes {
            throw ZephyrError(code: .subscriptionFetchFailed, message: "over size limit")
        }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        var chunk = [UInt8]()
        chunk.reserveCapacity(64 * 1024)
        for try await b in bytes {
            chunk.append(b)
            if chunk.count == 64 * 1024 {
                data.append(contentsOf: chunk); chunk.removeAll(keepingCapacity: true)
                if UInt64(data.count) > maxBytes { throw ZephyrError(code: .subscriptionFetchFailed, message: "over size limit") }
            }
        }
        data.append(contentsOf: chunk)
        guard UInt64(data.count) <= maxBytes else { throw ZephyrError(code: .subscriptionFetchFailed, message: "over size limit") }
        return data
    }
}
