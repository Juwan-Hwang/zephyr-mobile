// 契约 §27：扩展侧的 sing-box 约定（标记、控制面解析、running.json）。

import XCTest

final class SingboxFilesTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("sbf-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    func testMarker() throws {
        XCTAssertFalse(SingboxFiles.wantsSingbox(core: dir), "没有标记（旧版 App）= mihomo")
        try Data("singbox".utf8).write(to: SingboxFiles.markerURL(core: dir))
        XCTAssertTrue(SingboxFiles.wantsSingbox(core: dir))
        try Data("mihomo\n".utf8).write(to: SingboxFiles.markerURL(core: dir))
        XCTAssertFalse(SingboxFiles.wantsSingbox(core: dir))
    }

    func testEndpointAndMode() {
        let json = #"{"experimental":{"clash_api":{"external_controller":"127.0.0.1:19190","secret":"0123456789abcdef0123456789abcdef","default_mode":"rule"}}}"#
        XCTAssertEqual(SingboxFiles.endpoint(configJSON: json), .init(tcp: "127.0.0.1:19190", secret: "0123456789abcdef0123456789abcdef"))
        XCTAssertEqual(SingboxFiles.defaultMode(configJSON: json), "rule")
        XCTAssertNil(SingboxFiles.endpoint(configJSON: #"{"experimental":{"clash_api":{"external_controller":"127.0.0.1:1"}}}"#), "缺 secret")
        XCTAssertNil(SingboxFiles.endpoint(configJSON: "{}"))
    }

    func testRunningFile() throws {
        let url = dir.appendingPathComponent("singbox/running.json")
        SingboxFiles.publishRunning(.init(tcp: "127.0.0.1:19190", secret: "s"), to: url)
        let back = try JSONDecoder().decode(SingboxFiles.Endpoint.self, from: Data(contentsOf: url))
        XCTAssertEqual(back, .init(tcp: "127.0.0.1:19190", secret: "s"))
        SingboxFiles.clearRunning(at: url)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testStubBridgeHasNoSingbox() {
        XCTAssertEqual(MihomoBridge.shared.singboxVersion, "", "桩构建没有 sing-box")
        XCTAssertThrowsError(try MihomoBridge().reloadSingbox(config: "{}"))
    }
}
