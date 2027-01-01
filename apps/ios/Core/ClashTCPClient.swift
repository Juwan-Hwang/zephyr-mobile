// 契约 §27.d：sing-box 的 clash_api 只听 loopback TCP（`127.0.0.1:<port>` + `Authorization: Bearer <secret>`），
// 路径与语义与 mihomo 相同。`LiveControl` 是 CoreEngine 实时部分要用的那几个调用：mihomo 走核心的 `MihomoClient`（unix socket），
// sing-box 走这里的 `ClashTCPClient`。JSON 映射照抄 core-mobile `mihomo.rs`（与 Android `TcpLive.kt` 同一份规则）。
// 阻塞调用：只在 liveQueue（后台并发队列）上用。

import Foundation

protocol LiveControl: Sendable {
    func policyGroups() throws -> [PolicyGroup]
    func groupMembers(group: String, offset: UInt32, limit: UInt32) throws -> [GroupMember]
    func selectInGroup(group: String, member: String) throws
    func testGroup(group: String, url: String, timeoutMs: UInt32) throws -> [GroupMember]
    func activeConnections(limit: UInt32) throws -> [ConnectionInfo]
    func hostTrace(host: String) throws -> HostTrace
    func closeConnection(id: String) throws
    func closeAllConnections() throws
}

extension MihomoClient: LiveControl {}

/// 扩展起 sing-box 后写给 App 的控制面（App Group/singbox/running.json）。
struct ClashEndpoint: Codable, Equatable, Sendable {
    var tcp: String
    var secret: String
}

final class ClashTCPClient: LiveControl, @unchecked Sendable {
    let endpoint: ClashEndpoint
    let timeout: TimeInterval
    private let session: URLSession

    init(_ endpoint: ClashEndpoint, timeout: TimeInterval = 5, session: URLSession = ClashTCPClient.defaultSession) {
        self.endpoint = endpoint
        self.timeout = timeout
        self.session = session
    }

    static let defaultSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.connectionProxyDictionary = [:]   // 本机控制口，不走系统代理
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        cfg.timeoutIntervalForRequest = 10
        return URLSession(configuration: cfg)
    }()

    // MARK: LiveControl

    func policyGroups() throws -> [PolicyGroup] {
        try ClashJSON.policyGroups(try json("GET", "/proxies"))
    }

    func groupMembers(group: String, offset: UInt32, limit: UInt32) throws -> [GroupMember] {
        try ClashJSON.groupMembers(try json("GET", "/proxies"), group: group, offset: offset, limit: limit)
    }

    func selectInGroup(group: String, member: String) throws {
        _ = try request("PUT", "/proxies/\(ClashJSON.enc(group))", body: ["name": member])
    }

    func testGroup(group: String, url: String, timeoutMs: UInt32) throws -> [GroupMember] {
        let path = "/group/\(ClashJSON.enc(group))/delay?url=\(ClashJSON.enc(url))&timeout=\(timeoutMs)"
        return ClashJSON.testGroup(try json("GET", path, timeout: max(timeout, TimeInterval(timeoutMs) / 1000 + 5)))
    }

    func activeConnections(limit: UInt32) throws -> [ConnectionInfo] {
        var v = ClashJSON.connections(try json("GET", "/connections"))
        v.sort { $0.startedAt > $1.startedAt }
        return Array(v.prefix(Int(min(limit, 200))))
    }

    func hostTrace(host: String) throws -> HostTrace {
        try ClashJSON.hostTrace(try json("GET", "/connections"), host: host)
    }

    func closeConnection(id: String) throws { _ = try request("DELETE", "/connections/\(ClashJSON.enc(id))") }

    func closeAllConnections() throws { _ = try request("DELETE", "/connections") }

    func setMode(_ mode: String) throws { _ = try request("PATCH", "/configs", body: ["mode": mode]) }

    // MARK: HTTP

    private func json(_ method: String, _ path: String, timeout: TimeInterval? = nil) throws -> Any {
        let data = try request(method, path, timeout: timeout)
        guard !data.isEmpty, let v = try? JSONSerialization.jsonObject(with: data) else {
            throw MobileError.Io("clash_api: bad json")
        }
        return v
    }

    @discardableResult
    func request(_ method: String, _ path: String, body: [String: String]? = nil, timeout: TimeInterval? = nil) throws -> Data {
        guard let url = URL(string: "http://\(endpoint.tcp)\(path)") else { throw MobileError.Io("clash_api: bad url") }
        var req = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout ?? self.timeout)
        req.httpMethod = method
        req.setValue("Bearer \(endpoint.secret)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let box = ResultBox()
        let done = DispatchSemaphore(value: 0)
        session.dataTask(with: req) { data, resp, err in
            box.set(data, resp as? HTTPURLResponse, err)
            done.signal()
        }.resume()
        done.wait()
        let (data, resp, err) = box.get()
        if let err { throw MobileError.Io("clash_api: \(err.localizedDescription)") }
        guard let resp else { throw MobileError.Io("clash_api: no response") }
        switch resp.statusCode {
        case 200..<300: return data ?? Data()
        case 404: throw MobileError.NotFound("clash_api \(method) \(path.split(separator: "?").first ?? "")")
        default: throw MobileError.Io("clash_api: HTTP \(resp.statusCode)")
        }
    }

    private final class ResultBox: @unchecked Sendable {
        private let lock = NSLock()
        private var value: (Data?, HTTPURLResponse?, Error?) = (nil, nil, nil)
        func set(_ d: Data?, _ r: HTTPURLResponse?, _ e: Error?) { lock.withLock { value = (d, r, e) } }
        func get() -> (Data?, HTTPURLResponse?, Error?) { lock.withLock { value } }
    }
}

/// clash_api JSON → 核心的记录类型；与 `mihomo.rs` 逐项一致（纯函数，单测覆盖）。
enum ClashJSON {
    static func enc(_ s: String) -> String {
        var out = ""
        for b in s.utf8 {
            let c = Character(UnicodeScalar(b))
            if (b < 0x80 && (c.isLetter || c.isNumber)) || "-._~".utf8.contains(b) { out.append(c) }
            else { out += String(format: "%%%02X", b) }
        }
        return out
    }

    static func groupType(_ t: String) -> GroupType? {
        switch t {
        case "Selector": .select
        case "URLTest": .urlTest
        case "Fallback": .fallback
        case "LoadBalance": .loadBalance
        case "Relay": .relay
        default: nil
        }
    }

    /// (毫秒，0 → -1；测于何时)
    static func lastDelay(_ p: [String: Any]?) -> (Int32, Int64)? {
        guard let h = (p?["history"] as? [[String: Any]])?.last, let d = (h["delay"] as? NSNumber)?.int32Value else { return nil }
        let at = (h["time"] as? String).flatMap(rfc3339Millis) ?? 0
        return (d == 0 ? -1 : d, at)
    }

    private static func proxies(_ v: Any) throws -> [String: [String: Any]] {
        guard let p = (v as? [String: Any])?["proxies"] as? [String: Any] else { throw MobileError.Io("clash_api: proxies") }
        return p.compactMapValues { $0 as? [String: Any] }
    }

    static func policyGroups(_ v: Any) throws -> [PolicyGroup] {
        let proxies = try proxies(v)
        let order = proxies["GLOBAL"]?["all"] as? [String] ?? []
        let names = proxies.keys.filter { $0 != "GLOBAL" }.sorted {
            let a = order.firstIndex(of: $0) ?? Int.max, b = order.firstIndex(of: $1) ?? Int.max
            return a != b ? a < b : $0 < $1
        }
        return names.compactMap { n in
            guard let p = proxies[n], let t = p["type"] as? String, let gt = groupType(t) else { return nil }
            let all = p["all"] as? [String]
            let tested = all?.compactMap { lastDelay(proxies[$0])?.1 }.max()
            return PolicyGroup(name: n, groupType: gt, selected: p["now"] as? String, memberCount: Int32(all?.count ?? 0),
                               testedAt: tested.flatMap { $0 > 0 ? $0 : nil })
        }
    }

    static func groupMembers(_ v: Any, group: String, offset: UInt32, limit: UInt32) throws -> [GroupMember] {
        let proxies = try proxies(v)
        guard let g = proxies[group] else { throw MobileError.NotFound("group \(group)") }
        let all = g["all"] as? [String] ?? []
        return all.dropFirst(Int(offset)).prefix(Int(min(limit, 500))).map { m in
            GroupMember(name: m, proxyType: proxies[m]?["type"] as? String ?? "", latencyMs: lastDelay(proxies[m])?.0)
        }
    }

    static func testGroup(_ v: Any) -> [GroupMember] {
        let o = v as? [String: Any] ?? [:]
        let out = o.map { k, d -> GroupMember in
            let ms = (d as? NSNumber)?.int64Value ?? 0
            return GroupMember(name: k, proxyType: "", latencyMs: ms > 0 ? Int32(clamping: ms) : -1)
        }
        return out.sorted {
            let a = ($0.latencyMs ?? .max) < 0 ? Int32.max : ($0.latencyMs ?? .max)
            let b = ($1.latencyMs ?? .max) < 0 ? Int32.max : ($1.latencyMs ?? .max)
            return a != b ? a < b : $0.name < $1.name
        }
    }

    static func connection(_ v: [String: Any]) -> ConnectionInfo? {
        guard let m = v["metadata"] as? [String: Any], let id = v["id"] as? String else { return nil }
        let hostName = (m["host"] as? String).flatMap { $0.isEmpty ? nil : $0 }
        guard let host = hostName ?? (m["destinationIP"] as? String) else { return nil }
        let chains = v["chains"] as? [String] ?? []
        let rule = v["rule"] as? String ?? ""
        let payload = v["rulePayload"] as? String ?? ""
        return ConnectionInfo(
            id: id, host: host,
            app: (m["process"] as? String).flatMap { $0.isEmpty ? nil : $0 },
            scene: chains.count > 1 ? chains.last : nil,
            node: chains.first ?? "DIRECT",
            upBytes: (v["upload"] as? NSNumber)?.int64Value ?? 0,
            downBytes: (v["download"] as? NSNumber)?.int64Value ?? 0,
            startedAt: (v["start"] as? String).flatMap(rfc3339Millis) ?? 0,
            rule: payload.isEmpty ? rule : "\(rule),\(payload)")
    }

    static func connections(_ v: Any) -> [ConnectionInfo] {
        ((v as? [String: Any])?["connections"] as? [[String: Any]] ?? []).compactMap(connection)
    }

    static func hostTrace(_ v: Any, host: String) throws -> HostTrace {
        let raw = ((v as? [String: Any])?["connections"] as? [[String: Any]] ?? []).filter { connection($0)?.host == host }
        guard let latest = raw.max(by: { ((($0["start"] as? String).flatMap(rfc3339Millis)) ?? 0) < ((($1["start"] as? String).flatMap(rfc3339Millis)) ?? 0) }),
              let c = connection(latest) else { throw MobileError.NotFound("host \(host)") }
        let conns = raw.compactMap(connection)
        return HostTrace(host: host, lastSeenAt: c.startedAt, connections: Int32(conns.count),
                         totalBytes: conns.reduce(0) { $0 + $1.upBytes + $1.downBytes }, rule: c.rule,
                         chain: (latest["chains"] as? [String] ?? []).reversed(), scene: c.scene, node: c.node)
    }

    /// RFC 3339（可带任意位小数、Z 或 ±hh:mm）→ 毫秒。
    static func rfc3339Millis(_ s: String) -> Int64? {
        let re = #/^(\d{4})-(\d{2})-(\d{2})[Tt ](\d{2}):(\d{2}):(\d{2})(?:\.(\d+))?([Zz]|[+-]\d{2}:\d{2})$/#
        guard let m = s.wholeMatch(of: re) else { return nil }
        var comps = DateComponents()
        comps.year = Int(m.1); comps.month = Int(m.2); comps.day = Int(m.3)
        comps.hour = Int(m.4); comps.minute = Int(m.5); comps.second = Int(m.6)
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        guard let base = cal.date(from: comps) else { return nil }
        let frac = m.7.map { String($0.prefix(3)).padding(toLength: 3, withPad: "0", startingAt: 0) }.flatMap { Int64($0) } ?? 0
        var off: Int64 = 0
        let z = String(m.8)
        if z != "Z" && z != "z" {
            let sign: Int64 = z.hasPrefix("-") ? -1 : 1
            let hh = Int64(z.dropFirst().prefix(2)) ?? 0, mm = Int64(z.suffix(2)) ?? 0
            off = sign * (hh * 3600 + mm * 60)
        }
        return (Int64(base.timeIntervalSince1970) - off) * 1000 + frac
    }
}
