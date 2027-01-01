// 契约 §30.b / §30.c：sing-box 的网卡信息由平台推送（zs_update_interfaces + zs_update_default_interface）。
// 扩展里 sing-box 看不到底层网卡变化，必须在 zs_start 前推一次、之后每次底层网络变化再推（NWPathMonitor）。
// 网卡列表来自 getifaddrs，排除隧道自己的 utun / ipsec 与回环；默认网卡取 NWPath 的首个物理接口。

import Darwin
import Foundation
import Network

enum PlatformInterfaces {
    struct Iface: Encodable, Equatable {
        var name: String
        var index: Int
        var mtu: Int
        var addresses: [String]
        var flags: UInt32
        var type: String
        var metered: Bool?
    }

    struct Default: Equatable {
        var name: String
        var index: Int32
        var expensive: Bool
        var constrained: Bool
        static let none = Default(name: "", index: -1, expensive: false, constrained: false)
    }

    /// 隧道自身与系统虚拟接口（不交给 sing-box 当出口）。
    static func isVirtual(_ name: String) -> Bool {
        ["utun", "ipsec", "lo", "gif", "stf", "awdl", "llw", "anpi", "ap", "bridge"].contains { name.hasPrefix($0) }
    }

    static func type(of name: String) -> String {
        if name.hasPrefix("en") { return "wifi" }
        if name.hasPrefix("pdp_ip") { return "cellular" }
        return "other"
    }

    /// 前缀长度（掩码里 1 的个数）。
    static func prefixLength(_ mask: [UInt8]) -> Int { mask.reduce(0) { $0 + $1.nonzeroBitCount } }

    /// getifaddrs → 网卡列表（只含有地址、已 UP 的物理接口），按名称排序。
    static func current() -> [Iface] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return [] }
        defer { freeifaddrs(head) }
        var byName: [String: Iface] = [:]
        var p: UnsafeMutablePointer<ifaddrs>? = first
        while let cur = p {
            defer { p = cur.pointee.ifa_next }
            let name = String(cString: cur.pointee.ifa_name)
            let flags = UInt32(cur.pointee.ifa_flags)
            guard !isVirtual(name), flags & UInt32(IFF_UP) != 0, let sa = cur.pointee.ifa_addr else { continue }
            var entry = byName[name] ?? Iface(name: name, index: Int(if_nametoindex(name)), mtu: 1500, addresses: [],
                                              flags: flags, type: type(of: name), metered: type(of: name) == "cellular" ? true : nil)
            if sa.pointee.sa_family == UInt8(AF_LINK), let data = cur.pointee.ifa_data {
                let mtu = Int(data.assumingMemoryBound(to: if_data.self).pointee.ifi_mtu)
                if mtu > 0 { entry.mtu = mtu }
            } else if let cidr = cidr(sa, cur.pointee.ifa_netmask) {
                entry.addresses.append(cidr)
            }
            byName[name] = entry
        }
        return byName.values.filter { !$0.addresses.isEmpty }.sorted { $0.name < $1.name }
    }

    private static func cidr(_ sa: UnsafeMutablePointer<sockaddr>, _ mask: UnsafeMutablePointer<sockaddr>?) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let len = socklen_t(sa.pointee.sa_family == UInt8(AF_INET6) ? MemoryLayout<sockaddr_in6>.size : MemoryLayout<sockaddr_in>.size)
        switch Int32(sa.pointee.sa_family) {
        case AF_INET:
            guard getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            var bits = 32
            if let mask {
                let m = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee.sin_addr.s_addr }
                bits = prefixLength(withUnsafeBytes(of: m) { Array($0) })
            }
            return "\(String(cString: host))/\(bits)"
        case AF_INET6:
            guard getnameinfo(sa, len, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else { return nil }
            var bits = 128
            if let mask {
                let m = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
                bits = prefixLength(withUnsafeBytes(of: m) { Array($0) })
            }
            // 去掉 %en0 作用域后缀
            let addr = String(cString: host).split(separator: "%").first.map(String.init) ?? ""
            return "\(addr)/\(bits)"
        default:
            return nil
        }
    }

    static func json(_ list: [Iface]) -> String {
        guard let d = try? JSONEncoder().encode(list) else { return "[]" }
        return String(decoding: d, as: UTF8.self)
    }

    /// NWPath 的首个物理接口（排除 utun 自己）；没有网络为 `.none`。
    static func defaultInterface(_ path: NWPath) -> Default {
        guard path.status == .satisfied,
              let i = path.availableInterfaces.first(where: { $0.type != .other && $0.type != .loopback }) else { return .none }
        return Default(name: i.name, index: Int32(i.index), expensive: path.isExpensive, constrained: path.isConstrained)
    }

    /// 还没有 NWPath（zs_start 前）时的猜测：优先 Wi‑Fi（en*），否则蜂窝（pdp_ip*）。
    static func guessDefault(_ list: [Iface]) -> Default {
        let pick = list.first { $0.type == "wifi" && $0.addresses.contains { !$0.contains(":") } }
            ?? list.first { $0.type == "cellular" }
            ?? list.first
        guard let pick else { return .none }
        return Default(name: pick.name, index: Int32(pick.index), expensive: pick.type == "cellular", constrained: false)
    }
}
