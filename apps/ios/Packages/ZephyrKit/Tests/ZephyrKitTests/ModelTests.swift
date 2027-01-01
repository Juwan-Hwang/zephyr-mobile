import XCTest
@testable import ZephyrKit

final class ModelTests: XCTestCase {

    func json<T: Encodable>(_ v: T) throws -> [String: Any] {
        let enc = JSONEncoder(); enc.outputFormatting = .sortedKeys
        return try JSONSerialization.jsonObject(with: enc.encode(v)) as! [String: Any]
    }

    func testSnakeCaseKeys() throws {
        let n = NodeSummary(id: 100_000_003, name: "东京 NTT BGP 01 ×2", region: "JP", city: "东京", carrier: "NTT", tag: "BGP",
                            protocol: "VLESS", multiplier: 2, latencyMs: 61)
        let j = try json(n)
        XCTAssertEqual(j["latency_ms"] as? Int, 61)
        XCTAssertEqual(j["protocol"] as? String, "VLESS")
        XCTAssertEqual(n.protocol, "VLESS")

        let s = ConnectionState(status: .connected, mode: .global, since: 1, globalNodeId: 7)
        XCTAssertEqual(try json(s)["global_node_id"] as? Int, 7)
        XCTAssertEqual(try json(TrafficSample(at: 1, upBps: 2, downBps: 3))["down_bps"] as? Int, 3)
        XCTAssertEqual(try json(RegionSection(region: "JP", name: "日本", count: 1, rowOffset: 5))["row_offset"] as? Int, 5)
        XCTAssertEqual(try json(GroupTypeBox(t: .urlTest))["t"] as? String, "url_test")
        XCTAssertEqual(try json(ZephyrError(code: .vpnPermissionDenied, message: "x"))["code"] as? String, "vpn_permission_denied")
        XCTAssertEqual(SceneSource.subscriptionGroup.rawValue, "subscription_group")
        XCTAssertEqual(CommandKind.openNodeQuery.rawValue, "open_node_query")
        XCTAssertEqual(ErrorCode.allCases.count, 17)   // §26.e 追加 override_invalid；§27.f 追加 kernel_unavailable / kernel_unsupported
        XCTAssertEqual(ErrorCode.overrideInvalid.rawValue, "override_invalid")
        XCTAssertEqual(ErrorCode.subscriptionNotFound.rawValue, "subscription_not_found")
    }

    struct GroupTypeBox: Codable { var t: GroupType }

    func testRoundTrip() throws {
        let sub = Subscription(id: "nebula", name: "Nebula Cloud", nodeCount: 8204, remainingBytes: 86_400_000_000, autoUpdateHours: 12,
                               lastDiff: SubscriptionDiff(addedNodes: 1204, removedNodes: 318, ruleChanges: 0, overridesKept: true, scenesRetested: true))
        let back = try JSONDecoder().decode(Subscription.self, from: JSONEncoder().encode(sub))
        XCTAssertEqual(back, sub)
        let st = Settings(onDemand: true, trustedWifi: ["家"], disconnectOnTrusted: true, localProxyPort: 7890, localProxyAuth: false,
                          testOnWifiOnly: true, latencyTtlHours: 24, autoUpdateHours: 12, updateOnWifiOnly: true, showChangesBeforeUpdate: true,
                          dns: DnsSettings(), tun: TunSettings(), accent: .blue, appearance: .system, shareAnonymousPattern: true)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: JSONEncoder().encode(st)), st)
        XCTAssertNotNil(try json(st)["show_changes_before_update"])
    }

    /// #207 E09/U8：默认值与契约 §13 一致。
    func testTunnelDefaultsMatchContract() {
        XCTAssertEqual(TunSettings().stack, .gvisor)
        XCTAssertEqual(TunSettings().mtu, 9000)
        XCTAssertEqual(DnsSettings().nameservers, ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"])
        XCTAssertEqual(DnsSettings().fallback, [])  // 契约 v0.11 §23.a
        XCTAssertTrue(DnsSettings().fakeIp)
        XCTAssertFalse(DnsSettings().ipv6)
    }

    private func legacySettingsJSON(stack: String, nameservers: [String], fallback: [String]) throws -> Data {
        let st = Settings(onDemand: false, trustedWifi: [], disconnectOnTrusted: false, localProxyPort: 7890, localProxyAuth: true,
                          testOnWifiOnly: true, latencyTtlHours: 24, autoUpdateHours: 12, updateOnWifiOnly: true, showChangesBeforeUpdate: true,
                          dns: DnsSettings(), tun: TunSettings(), accent: .blue, appearance: .system, shareAnonymousPattern: false)
        var obj = try json(st)
        obj["dns"] = ["fake_ip": true, "nameservers": nameservers, "fallback": fallback, "ipv6": false]
        obj["tun"] = ["stack": stack, "mtu": 9000, "ipv6": false, "strict_route": true]
        return try JSONSerialization.data(withJSONObject: obj)
    }

    /// 旧版本落盘的出厂值迁移到契约默认值。
    func testLegacyTunnelDefaultsMigrate() throws {
        let data = try legacySettingsJSON(stack: "system",
                                          nameservers: ["https://doh.pub/dns-query", "https://dns.alidns.com/dns-query"],
                                          fallback: ["https://1.1.1.1/dns-query", "https://dns.google/dns-query"])
        let s = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(s.tun.stack, .gvisor)
        XCTAssertEqual(s.dns.nameservers, DnsSettings.defaultNameservers)
        XCTAssertEqual(s.dns.fallback, DnsSettings.defaultFallback)
        XCTAssertEqual(s.dns.fallback, [])
    }

    /// 契约 v0.11 §23.a：落盘值恰好是 v0.10 的默认 fallback（仅 1.1.1.1）时平台原样保留，由核心按空处理。
    func testPreviousDefaultFallbackKeptAsIs() throws {
        let data = try legacySettingsJSON(stack: "gvisor", nameservers: DnsSettings.defaultNameservers,
                                          fallback: ["https://1.1.1.1/dns-query"])
        let s = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(s.dns.fallback, ["https://1.1.1.1/dns-query"])
        XCTAssertEqual(s.dns.nameservers, DnsSettings.defaultNameservers)
        XCTAssertEqual(s.tun.stack, .gvisor)
    }

    /// DNS 不是旧出厂值（用户 / 导入改过）时一律保留，栈也不动。
    func testCustomTunnelSettingsKept() throws {
        let data = try legacySettingsJSON(stack: "system", nameservers: ["https://example.com/dns-query"],
                                          fallback: ["https://1.1.1.1/dns-query", "https://dns.google/dns-query"])
        let s = try JSONDecoder().decode(Settings.self, from: data)
        XCTAssertEqual(s.tun.stack, .system)
        XCTAssertEqual(s.dns.nameservers, ["https://example.com/dns-query"])
        XCTAssertEqual(s.dns.fallback.count, 2)
    }

    /// 契约 §27.a：内核设置。旧数据无此键 → mihomo；桌面写法 sing-box 视为 singbox；不认识的值按 mihomo。
    func testKernelSetting() throws {
        var stripped = try JSONSerialization.jsonObject(with: legacySettingsJSON(stack: "gvisor", nameservers: DnsSettings.defaultNameservers,
                                                                                  fallback: [])) as! [String: Any]
        stripped.removeValue(forKey: "kernel")
        let base = try JSONSerialization.data(withJSONObject: stripped)
        XCTAssertEqual(try JSONDecoder().decode(Settings.self, from: base).kernel, .mihomo)
        for (raw, want) in [("singbox", KernelKind.singbox), ("sing-box", .singbox), ("mihomo", .mihomo), ("xray", .mihomo)] {
            var obj = try JSONSerialization.jsonObject(with: base) as! [String: Any]
            obj["kernel"] = raw
            let s = try JSONDecoder().decode(Settings.self, from: JSONSerialization.data(withJSONObject: obj))
            XCTAssertEqual(s.kernel, want, raw)
        }
        var st = try JSONDecoder().decode(Settings.self, from: base)
        st.kernel = .singbox
        let enc = try JSONSerialization.jsonObject(with: JSONEncoder().encode(st)) as! [String: Any]
        XCTAssertEqual(enc["kernel"] as? String, "singbox")
        XCTAssertEqual(KernelKind.singbox.displayName, "sing-box")
    }

    func testLocateRow() {
        let secs = [RegionSection(region: "US", name: "美国", count: 3, rowOffset: 0),
                    RegionSection(region: "JP", name: "日本", count: 2, rowOffset: 4)]
        XCTAssertEqual(secs.locate(row: 0), .header(section: 0))
        XCTAssertEqual(secs.locate(row: 1), .node(section: 0, indexInSection: 0, ordinal: 0))
        XCTAssertEqual(secs.locate(row: 3), .node(section: 0, indexInSection: 2, ordinal: 2))
        XCTAssertEqual(secs.locate(row: 4), .header(section: 1))
        XCTAssertEqual(secs.locate(row: 6), .node(section: 1, indexInSection: 1, ordinal: 4))
        XCTAssertNil(secs.locate(row: 7))
        XCTAssertEqual(LogLevel.warning > LogLevel.info, true)
    }

    /// 契约 §26.b：从 `override_invalid: <类别>: <原文>`（可能带 MobileError 外层包装）取类别。
    func testOverrideScriptErrorKindFromMessage() {
        XCTAssertEqual(OverrideScriptErrorKind.from(message: "override_invalid: syntax: SyntaxError: unexpected token"), .syntax)
        XCTAssertEqual(OverrideScriptErrorKind.from(message: #"Invalid("override_invalid: bad_return: main returned null")"#), .badReturn)
        XCTAssertEqual(OverrideScriptErrorKind.from(message: "override_invalid: too_large: 2 MB"), .tooLarge)
        XCTAssertNil(OverrideScriptErrorKind.from(message: "override_invalid: wat: x"))
        XCTAssertNil(OverrideScriptErrorKind.from(message: "subscription_invalid"))
        XCTAssertEqual(OverrideScriptErrorKind.allCases.map(\.rawValue),
                       ["syntax", "runtime", "timeout", "memory", "bad_return", "rejected", "too_large", "invalid_output", "unsupported"])
    }
}
