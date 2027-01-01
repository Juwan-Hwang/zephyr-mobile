// 契约 §27.d：sing-box clash_api（loopback TCP）的 JSON 映射，与 core-mobile mihomo.rs 的单测同一组数据。

import XCTest

final class ClashJSONTests: XCTestCase {

    static let proxies = #"""
    {"proxies":{
      "GLOBAL":{"type":"Selector","now":"AI","all":["AI","视频","节点选择"]},
      "AI":{"type":"Selector","now":"US Fixed IP","all":["US Fixed IP","新加坡 02"]},
      "视频":{"type":"URLTest","now":"香港 HKT","all":["香港 HKT"]},
      "节点选择":{"type":"Fallback","now":"新加坡 02","all":["新加坡 02","香港 HKT"]},
      "US Fixed IP":{"type":"Relay","all":["US-Fixed-01"]},
      "US-Fixed-01":{"type":"Vless","history":[{"time":"2026-11-06T01:40:00Z","delay":168}]},
      "新加坡 02":{"type":"Trojan","history":[{"time":"2026-11-06T01:41:00.5+00:00","delay":0}]},
      "香港 HKT":{"type":"Hysteria2","history":[]}
    }}
    """#

    static let conns = #"""
    {"downloadTotal":1,"uploadTotal":1,"connections":[
      {"id":"c1","metadata":{"host":"claude.ai","destinationIP":"1.1.1.1","process":""},"upload":100,"download":1000,"start":"2026-11-06T09:41:00.123Z","chains":["US-Fixed-01","US Fixed IP","AI"],"rule":"DomainSuffix","rulePayload":"claude.ai"},
      {"id":"c2","metadata":{"host":"claude.ai","destinationIP":"1.1.1.1"},"upload":1,"download":9,"start":"2026-11-06T09:41:01Z","chains":["US-Fixed-01","US Fixed IP","AI"],"rule":"DomainSuffix","rulePayload":"claude.ai"},
      {"id":"c3","metadata":{"host":"","destinationIP":"36.1.2.3"},"upload":5,"download":5,"start":"2026-11-06T09:40:00Z","chains":["DIRECT"],"rule":"GeoIP","rulePayload":"CN"}
    ]}
    """#

    private func obj(_ s: String) throws -> Any { try JSONSerialization.jsonObject(with: Data(s.utf8)) }

    func testPolicyGroupsInGlobalOrder() throws {
        let g = try ClashJSON.policyGroups(try obj(Self.proxies))
        XCTAssertEqual(g.map(\.name), ["AI", "视频", "节点选择", "US Fixed IP"])
        XCTAssertEqual(g[0].groupType, .select)
        XCTAssertEqual(g[0].selected, "US Fixed IP")
        XCTAssertEqual(g[0].memberCount, 2)
        XCTAssertEqual(g[1].groupType, .urlTest)
        XCTAssertEqual(g[2].groupType, .fallback)
        XCTAssertEqual(g[3].groupType, .relay)
        XCTAssertEqual(g[3].testedAt, 1_793_929_200_000)
    }

    func testGroupMembers() throws {
        let m = try ClashJSON.groupMembers(try obj(Self.proxies), group: "节点选择", offset: 0, limit: 10)
        XCTAssertEqual(m.map(\.name), ["新加坡 02", "香港 HKT"])
        XCTAssertEqual(m[0].proxyType, "Trojan")
        XCTAssertEqual(m[0].latencyMs, -1, "delay 0 = 超时")
        XCTAssertNil(m[1].latencyMs)
        XCTAssertThrowsError(try ClashJSON.groupMembers(try obj(Self.proxies), group: "nope", offset: 0, limit: 10))
    }

    func testTestGroupSortsTimeoutsLast() throws {
        let t = ClashJSON.testGroup(try obj(#"{"新加坡 02":0,"US Fixed IP":168,"b":50}"#))
        XCTAssertEqual(t.map(\.name), ["b", "US Fixed IP", "新加坡 02"])
        XCTAssertEqual(t.last?.latencyMs, -1)
    }

    func testConnectionsAndTrace() throws {
        let c = ClashJSON.connections(try obj(Self.conns))
        XCTAssertEqual(c.count, 3)
        XCTAssertEqual(c[0].host, "claude.ai")
        XCTAssertNil(c[0].app)
        XCTAssertEqual(c[0].scene, "AI")
        XCTAssertEqual(c[0].node, "US-Fixed-01")
        XCTAssertEqual(c[0].rule, "DomainSuffix,claude.ai")
        XCTAssertEqual(c[0].startedAt, 1_793_958_060_123)
        XCTAssertEqual(c[2].host, "36.1.2.3")
        XCTAssertNil(c[2].scene)
        let tr = try ClashJSON.hostTrace(try obj(Self.conns), host: "claude.ai")
        XCTAssertEqual(tr.connections, 2)
        XCTAssertEqual(tr.totalBytes, 1110)
        XCTAssertEqual(tr.chain, ["AI", "US Fixed IP", "US-Fixed-01"])
        XCTAssertEqual(tr.lastSeenAt, 1_793_958_061_000)
        XCTAssertThrowsError(try ClashJSON.hostTrace(try obj(Self.conns), host: "x.com"))
    }

    func testRFC3339AndEncoding() {
        XCTAssertEqual(ClashJSON.rfc3339Millis("1970-01-01T08:00:00+08:00"), 0)
        XCTAssertEqual(ClashJSON.rfc3339Millis("2026-11-06T01:41:00Z"), 1_793_929_260_000)
        XCTAssertEqual(ClashJSON.rfc3339Millis("2026-11-06T01:41:00.123456789Z"), 1_793_929_260_123)
        XCTAssertNil(ClashJSON.rfc3339Millis("yesterday"))
        XCTAssertEqual(ClashJSON.enc("香港 01/a"), "%E9%A6%99%E6%B8%AF%2001%2Fa")
        XCTAssertEqual(ClashJSON.enc("a-b_c.d~"), "a-b_c.d~")
    }

    func testTCPClientUnreachableThrowsMobileError() {
        let c = ClashTCPClient(ClashEndpoint(tcp: "127.0.0.1:9", secret: "x"), timeout: 1)
        XCTAssertThrowsError(try c.policyGroups()) { XCTAssertTrue($0 is MobileError) }
    }
}
