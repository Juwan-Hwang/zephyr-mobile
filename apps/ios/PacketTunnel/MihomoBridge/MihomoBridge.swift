// MihomoBridge —— 嵌入式 mihomo（mihomo-mobile，Zmihomo.xcframework，c-archive）的 Swift 包装。PacketTunnel 内唯一调用核心的地方。
//
// C ABI 见 mihomo-mobile/zmihomo.go：zm_start(home, yaml, ctlSock) / zm_reload / zm_stop / zm_running / zm_traffic /
// zm_memory / zm_set_memory_limit / zm_free_os_memory / zm_set_geodata_timeout / zm_version / zm_free。返回 char* 的函数：NULL = 成功，否则错误串（zm_free）。
//
// 配置由 App 侧 Rust 核心生成（CoreEngine.writeTunnelConfig），tun.file-descriptor 写哨兵值 -1；
// 扩展拿到 utun fd 后用 `injectingTunFD` 替换再启动（扩展进程不链接 Rust 核心，省 NE 内存）。
//
// 编译条件：MIHOMO_LINKED（project.yml 的 PacketTunnel 已置位并链接 Zmihomo.xcframework）；
// 未定义时为桩实现（ZephyrTests 直接编译本文件），Provider 在桩模式下拒绝启动隧道，避免“连上但流量黑洞”。

import Foundation
#if MIHOMO_LINKED
import Zmihomo
#endif

final class MihomoBridge: @unchecked Sendable {
    static let shared = MihomoBridge()

    struct Traffic: Sendable, Hashable {
        var up: Int64
        var down: Int64
        var upTotal: Int64
        var downTotal: Int64
        static let zero = Traffic(up: 0, down: 0, upTotal: 0, downTotal: 0)
    }

    enum BridgeError: Error, Sendable, Hashable {
        case alreadyRunning
        case notRunning
        case invalidArgument
        case core(message: String)
    }

    /// 是否链接了真实的 mihomo。
    static var isLinked: Bool {
        #if MIHOMO_LINKED
        return true
        #else
        return false
        #endif
    }

    /// 生成配置时写入的 fd 哨兵（契约 §14：iOS 由扩展替换为真实 utun fd）。
    static let fdSentinel = "file-descriptor: -1"

    /// 正在跑的内核（§27：同一时刻只跑一个；sing-box 的 zs_* 与 mihomo 的 zm_* 在同一个库里）。
    enum Kernel: String, Sendable { case mihomo, singbox }

    private let lock = NSLock()
    private var running = false
    private var kernel: Kernel = .mihomo
    private var config = ""
    private var homeDir = ""
    private var controllerSocket = ""

    var isRunning: Bool { lock.lock(); defer { lock.unlock() }; return running }
    var runningKernel: Kernel? { lock.lock(); defer { lock.unlock() }; return running ? kernel : nil }

    var currentMode: String {
        lock.lock(); defer { lock.unlock() }
        return Self.mode(in: config) ?? "rule"
    }

    // MARK: 纯函数（可单测）

    /// 把哨兵替换成真实 fd；找不到哨兵返回 nil（配置不是给 iOS 隧道生成的）。
    static func injectingTunFD(_ yaml: String, fd: Int32) -> String? {
        guard fd >= 0, yaml.contains(fdSentinel) else { return nil }
        return yaml.replacingOccurrences(of: fdSentinel, with: "file-descriptor: \(fd)")
    }

    /// 顶层 `mode:` 行替换为 rule/global/direct；没有则追加。
    static func settingMode(_ yaml: String, _ mode: String) -> String {
        guard ["rule", "global", "direct"].contains(mode) else { return yaml }
        var lines = yaml.components(separatedBy: "\n")
        if let i = lines.firstIndex(where: { $0.hasPrefix("mode:") }) {
            lines[i] = "mode: \(mode)"
            return lines.joined(separator: "\n")
        }
        return "mode: \(mode)\n" + yaml
    }

    static func mode(in yaml: String) -> String? {
        for line in yaml.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix("mode:") {
            return line.dropFirst("mode:".count).trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    // MARK: 地理数据（契约 §20、docs/geodata.md）

    /// mihomo 的地理数据加载器固定为 memconservative（mihomo 默认）：GeoSite.dat 按 16 KB 缓冲流式扫描，只把用到的分类读进 Go 堆。
    /// `standard` 会 ReadFile 整份 dat 再整份反序列化，几 MB 的文件会膨胀成十几 MB 的堆，NE 50 MB 上限扛不住；订阅写了也改掉。
    static let geodataLoader = "memconservative"

    /// 顶层 `geodata-loader:` 改成 memconservative；没有则不动（mihomo 默认就是它）。
    static func forcingGeodataLoader(_ yaml: String) -> String {
        var lines = yaml.components(separatedBy: "\n")
        guard let i = lines.firstIndex(where: { $0.hasPrefix("geodata-loader:") }) else { return yaml }
        lines[i] = "geodata-loader: \(geodataLoader)"
        return lines.joined(separator: "\n")
    }

    /// 顶层标量（`key: value`，去引号、去行尾注释）；没有为 nil。只看顶格的行，不解析嵌套。
    static func topLevelValue(_ key: String, in yaml: String) -> String? {
        let prefix = key + ":"
        for line in yaml.split(separator: "\n", omittingEmptySubsequences: true) where line.hasPrefix(prefix) {
            var v = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
            if let hash = v.range(of: " #") { v = String(v[..<hash.lowerBound]).trimmingCharacters(in: .whitespaces) }
            return v.trimmingCharacters(in: CharacterSet(charactersIn: "\"'"))
        }
        return nil
    }

    /// 打包文件（geoip.metadb、GeoSite.dat）之外，这份配置启动时还要读的地理数据：
    /// `geodata-mode: true` 时 GEOIP 读 GeoIP.dat；有 IP-ASN 规则时读 ASN.mmdb。给 zm_set_geodata_timeout 判断“本地是否齐全”用。
    static func extraGeodataFiles(_ yaml: String) -> [String] {
        var out: [String] = []
        if topLevelValue("geodata-mode", in: yaml)?.lowercased() == "true" { out.append("GeoIP.dat") }
        if yaml.contains("IP-ASN,") { out.append("ASN.mmdb") }
        return out
    }

    // MARK: 生命周期

    /// - Parameters:
    ///   - homeDir: mihomo 工作目录（缓存、规则集、GeoIP），App Group/core。
    ///   - config: 已注入 fd 的 YAML 正文。
    ///   - controllerSocket: external-controller-unix 路径（App 经它读策略组/连接）。
    func start(homeDir: String, config: String, controllerSocket: String) throws {
        guard !homeDir.isEmpty, !config.isEmpty else { throw BridgeError.invalidArgument }
        lock.lock(); defer { lock.unlock() }
        guard !running else { throw BridgeError.alreadyRunning }
        #if MIHOMO_LINKED
        if let err = Self.call3(homeDir, config, controllerSocket, zm_start) { throw BridgeError.core(message: err) }
        #endif
        self.homeDir = homeDir
        self.config = config
        self.controllerSocket = controllerSocket
        kernel = .mihomo
        running = true
    }

    func stop() {
        lock.lock(); defer { lock.unlock() }
        guard running else { return }
        #if MIHOMO_LINKED
        switch kernel {
        case .mihomo: zm_stop()
        case .singbox:
            zs_stop()
            _ = Self.take(zs_set_platform(nil, nil, nil))   // §30.b ⑤：停了之后才清回调
        }
        #endif
        running = false
    }

    /// 用新的 YAML（已注入 fd）热重载。
    func reload(config newConfig: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard running, kernel == .mihomo else { throw BridgeError.notRunning }
        #if MIHOMO_LINKED
        if let err = Self.call1(newConfig, zm_reload) { throw BridgeError.core(message: err) }
        #endif
        config = newConfig
    }

    /// "rule" | "global" | "direct"：改配置的 mode 行并热重载（不重建 TUN）。
    func setMode(_ newMode: String) throws {
        let next: String
        lock.lock()
        if running && kernel == .singbox { lock.unlock(); throw BridgeError.invalidArgument }   // sing-box 走 clash_api PATCH /configs
        let wasRunning = running
        next = Self.settingMode(config, newMode)
        if !wasRunning { config = next }
        lock.unlock()
        if wasRunning { try reload(config: next) }
    }

    // MARK: sing-box（契约 §27.c / §30）

    /// `sing-box 1.14.13`；本构建没编 sing-box（默认构建的桩）为空串。
    var singboxVersion: String {
        #if MIHOMO_LINKED
        guard let p = zs_version() else { return "" }
        defer { zm_free(p) }
        return String(cString: p)
        #else
        return ""
        #endif
    }

    /// 注册平台回调（§30.a）后用 utun fd 起 sing-box。iOS 上扩展自己的 socket 本就不进隧道，protect 直接返回 0；
    /// 不识别连接所属应用（find_owner = NULL）。fd 归平台（§30.c：Go 用 dup 的副本）。
    /// `interfacesJSON` / `defaultInterface`：§30.b 的首次推送（zs_set_platform 之后、zs_start 之前）。
    func startSingbox(homeDir: String, config: String, tunFD: Int32, interfacesJSON: String,
                      defaultInterface: PlatformInterfaces.Default) throws {
        guard !homeDir.isEmpty, !config.isEmpty else { throw BridgeError.invalidArgument }
        lock.lock(); defer { lock.unlock() }
        guard !running else { throw BridgeError.alreadyRunning }
        #if MIHOMO_LINKED
        if let err = Self.take(zs_set_platform({ _, _ in 0 }, nil, nil)) { throw BridgeError.core(message: err) }
        Self.pushNetwork(interfacesJSON, defaultInterface)
        let err = homeDir.withCString { ph in config.withCString { pc in
            Self.take(zs_start(UnsafeMutablePointer(mutating: ph), UnsafeMutablePointer(mutating: pc), tunFD))
        } }
        if let err {
            _ = Self.take(zs_set_platform(nil, nil, nil))
            throw BridgeError.core(message: err)
        }
        #endif
        self.homeDir = homeDir
        self.config = config
        self.controllerSocket = ""
        kernel = .singbox
        running = true
    }

    /// zs_reload：先检查再停 + 起（会断开现有连接，§27.b reloadIsDisruptive）；沿用 zs_start 的 home 与 fd。
    /// 新配置起不来时内核保持停止（§27.c）。
    func reloadSingbox(config newConfig: String) throws {
        lock.lock(); defer { lock.unlock() }
        guard running, kernel == .singbox else { throw BridgeError.notRunning }
        #if MIHOMO_LINKED
        if let err = Self.call1(newConfig, zs_reload) {
            if zs_running() == 0 { zs_stop(); _ = Self.take(zs_set_platform(nil, nil, nil)); running = false }
            throw BridgeError.core(message: err)
        }
        #endif
        config = newConfig
    }

    /// §30.b：底层网络变了（NWPathMonitor）→ 先推网卡列表再推默认网卡。sing-box 没在跑时不推。返回错误串（nil = 成功）。
    @discardableResult
    func updateSingboxNetwork(interfacesJSON: String, defaultInterface: PlatformInterfaces.Default) -> String? {
        guard runningKernel == .singbox else { return nil }
        #if MIHOMO_LINKED
        return Self.pushNetwork(interfacesJSON, defaultInterface)
        #else
        return nil
        #endif
    }

    #if MIHOMO_LINKED
    @discardableResult
    private static func pushNetwork(_ json: String, _ d: PlatformInterfaces.Default) -> String? {
        let a = call1(json, zs_update_interfaces)
        let b = d.name.withCString { pn in
            take(zs_update_default_interface(UnsafeMutablePointer(mutating: pn), d.index, d.expensive ? 1 : 0, d.constrained ? 1 : 0))
        }
        return a ?? b
    }
    #endif

    // MARK: 运行时

    func traffic() -> Traffic {
        #if MIHOMO_LINKED
        guard isRunning else { return .zero }
        var up: Int64 = 0, down: Int64 = 0, upTotal: Int64 = 0, downTotal: Int64 = 0
        if runningKernel == .singbox { zs_traffic(&up, &down, &upTotal, &downTotal) } else { zm_traffic(&up, &down, &upTotal, &downTotal) }
        return Traffic(up: up, down: down, upTotal: upTotal, downTotal: downTotal)
        #else
        return .zero
        #endif
    }

    /// mihomo 自报内存（字节）。
    func coreMemory() -> Int64 {
        #if MIHOMO_LINKED
        return Int64(zm_memory())
        #else
        return 0
        #endif
    }

    func setMemoryLimit(bytes: Int64) {
        #if MIHOMO_LINKED
        zm_set_memory_limit(bytes)
        #endif
    }

    /// 缺地理数据时 zm_start / zm_reload 前下载的总时限（毫秒）：<0 恢复默认 15000；0 = 只用本地文件，缺了立即返回 `geodata missing:`。
    /// zmihomo.h 由 cgo 按 //export 生成（tools/build-mihomo.sh ios），#317 起包含 zm_set_geodata_timeout，强引用即可。
    func setGeodataTimeout(ms: Int64) {
        #if MIHOMO_LINKED
        zm_set_geodata_timeout(ms)
        #endif
    }

    func freeOSMemory() {
        #if MIHOMO_LINKED
        zm_free_os_memory()
        #endif
    }

    var version: String {
        #if MIHOMO_LINKED
        guard let p = zm_version() else { return "" }
        defer { zm_free(p) }
        return String(cString: p)
        #else
        return "stub"
        #endif
    }

    /// 批量 URL 延迟测试（zm_url_test，不依赖隧道是否运行）；返回 `{"results":[…]}` 或 `{"error":…}`。阻塞，勿在主线程调用。
    func urlTest(proxiesJSON: String, url: String, timeoutMs: Int32, concurrency: Int32 = 16) -> String {
        #if MIHOMO_LINKED
        return proxiesJSON.withCString { pj in url.withCString { pu in
            guard let p = zm_url_test(UnsafeMutablePointer(mutating: pj), UnsafeMutablePointer(mutating: pu), timeoutMs, concurrency) else {
                return #"{"error":"null"}"#
            }
            defer { zm_free(p) }
            return String(cString: p)
        } }
        #else
        return #"{"error":"mihomo not linked"}"#
        #endif
    }

    /// 契约 §24.c：单节点出站的 SOCKS5 监听（127.0.0.1:0，随机用户名 / 密码，只做 CONNECT）。
    /// 成功 `{"id","port","user","pass"}`，失败 `{"error":"..."}`。不依赖 zm_start、不改运行配置。
    func probeListenerOpen(proxyJSON: String, idleMs: Int64) -> String {
        #if MIHOMO_LINKED
        return proxyJSON.withCString { pj in
            guard let p = zm_probe_listener_open(UnsafeMutablePointer(mutating: pj), idleMs) else { return #"{"error":"null"}"# }
            defer { zm_free(p) }
            return String(cString: p)
        }
        #else
        return #"{"error":"mihomo not linked"}"#
        #endif
    }

    /// 1 = 已关闭，0 = 不存在（已空闲关闭 / 从未打开）。
    @discardableResult
    func probeListenerClose(id: String) -> Bool {
        #if MIHOMO_LINKED
        return id.withCString { zm_probe_listener_close(UnsafeMutablePointer(mutating: $0)) } == 1
        #else
        return false
        #endif
    }

    /// 增量日志：`{"seq":N,"lines":[{seq,level,msg,at}]}`。
    func logs(since: Int64, minLevel: String, limit: Int32) -> String {
        #if MIHOMO_LINKED
        return minLevel.withCString { pl in
            guard let p = zm_logs(since, UnsafeMutablePointer(mutating: pl), limit) else { return #"{"seq":0,"lines":[]}"# }
            defer { zm_free(p) }
            return String(cString: p)
        }
        #else
        return #"{"seq":0,"lines":[]}"#
        #endif
    }

    // MARK: C 字符串调用

    #if MIHOMO_LINKED
    private static func take(_ p: UnsafeMutablePointer<CChar>?) -> String? {
        guard let p else { return nil }
        defer { zm_free(p) }
        let s = String(cString: p)
        return s.isEmpty ? "unknown error" : s
    }

    private static func call1(_ a: String, _ f: (UnsafeMutablePointer<CChar>?) -> UnsafeMutablePointer<CChar>?) -> String? {
        a.withCString { pa in take(f(UnsafeMutablePointer(mutating: pa))) }
    }

    private static func call3(_ a: String, _ b: String, _ c: String,
                              _ f: (UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?, UnsafeMutablePointer<CChar>?) -> UnsafeMutablePointer<CChar>?) -> String? {
        a.withCString { pa in b.withCString { pb in c.withCString { pc in
            take(f(UnsafeMutablePointer(mutating: pa), UnsafeMutablePointer(mutating: pb), UnsafeMutablePointer(mutating: pc)))
        } } }
    }
    #endif
}
