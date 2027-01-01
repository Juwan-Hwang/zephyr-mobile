// 契约 §30.b / §30.c：推给 sing-box 的网卡列表与默认网卡。

import XCTest

final class PlatformInterfacesTests: XCTestCase {

    func testVirtualInterfacesExcluded() {
        for n in ["utun0", "ipsec0", "lo0", "gif0", "stf0", "awdl0", "llw0", "anpi0", "ap1", "bridge0"] {
            XCTAssertTrue(PlatformInterfaces.isVirtual(n), n)
        }
        for n in ["en0", "pdp_ip0", "wlan0"] {
            XCTAssertFalse(PlatformInterfaces.isVirtual(n), n)
        }
    }

    func testTypes() {
        XCTAssertEqual(PlatformInterfaces.type(of: "en0"), "wifi")
        XCTAssertEqual(PlatformInterfaces.type(of: "pdp_ip0"), "cellular")
        XCTAssertEqual(PlatformInterfaces.type(of: "wlan0"), "other")
    }

    func testPrefixLength() {
        XCTAssertEqual(PlatformInterfaces.prefixLength([255, 255, 255, 0]), 24)
        XCTAssertEqual(PlatformInterfaces.prefixLength([255, 255, 255, 255]), 32)
        XCTAssertEqual(PlatformInterfaces.prefixLength([0, 0, 0, 0]), 0)
    }

    /// 模拟器上一般有 en0 / lo0：回环必须被排除，网卡条目带 CIDR 与 MTU。
    func testCurrentListShape() {
        let list = PlatformInterfaces.current()
        XCTAssertFalse(list.contains { $0.name == "lo0" }, "回环不交给 sing-box")
        for i in list {
            XCTAssertFalse(i.addresses.isEmpty, i.name)
            XCTAssertTrue(i.addresses.allSatisfy { $0.contains("/") }, "\(i.addresses)")
            XCTAssertGreaterThan(i.mtu, 0)
            XCTAssertGreaterThan(i.index, 0)
        }
        XCTAssertEqual(PlatformInterfaces.json(list).hasPrefix("["), true)
        XCTAssertEqual(PlatformInterfaces.json([]), "[]")
    }

    func testGuessDefaultPrefersWifi() {
        let wifi = PlatformInterfaces.Iface(name: "en0", index: 4, mtu: 1500, addresses: ["192.168.1.5/24"], flags: 0x9, type: "wifi", metered: nil)
        let cell = PlatformInterfaces.Iface(name: "pdp_ip0", index: 5, mtu: 1400, addresses: ["10.0.0.2/8"], flags: 0x9, type: "cellular", metered: true)
        XCTAssertEqual(PlatformInterfaces.guessDefault([cell, wifi]).name, "en0")
        XCTAssertEqual(PlatformInterfaces.guessDefault([cell]).name, "pdp_ip0")
        XCTAssertTrue(PlatformInterfaces.guessDefault([cell]).expensive)
        XCTAssertEqual(PlatformInterfaces.guessDefault([]), .none)
        XCTAssertEqual(PlatformInterfaces.Default.none.index, -1)
    }
}
