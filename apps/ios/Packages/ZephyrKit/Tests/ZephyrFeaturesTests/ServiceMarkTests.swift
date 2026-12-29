// copy-3.0 §24 解锁服务 Logo：services.json 的每个服务在两种配色下都能从资源目录取到图（否则会静默回退字母），
// bare 只给 Netflix，未知 id 走字母回退。
import XCTest
@testable import ZephyrDesign

final class ServiceMarkTests: XCTestCase {
    func testEveryServiceResolvesInBothThemes() {
        XCTAssertEqual(ZServiceMark.table.count, 26)
        for id in ZServiceMark.table.keys.sorted() {
            XCTAssertNotNil(ZServiceMark.asset(for: id, dark: false), "\(id) light")
            XCTAssertNotNil(ZServiceMark.asset(for: id, dark: true), "\(id) dark")
        }
    }

    func testFitAndFallback() {
        XCTAssertEqual(ZServiceMark.table.filter { $0.value.fit == .bare }.map(\.key), ["netflix"])
        XCTAssertEqual(ZServiceMark.spec(for: "openai_api")?.fit, .padded)
        XCTAssertNotEqual(ZServiceMark.spec(for: "chatgpt")?.light, ZServiceMark.spec(for: "chatgpt")?.dark)
        XCTAssertNil(ZServiceMark.spec(for: "no_such_service"))
        XCTAssertNil(ZServiceMark.asset(for: "no_such_service", dark: false))
    }
}
