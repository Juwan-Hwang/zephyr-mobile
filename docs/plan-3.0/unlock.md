# 移动端解锁检测设计（草案，2026-12-28）

**1. core-mobile 直接依赖 zephyr-unlock：可以，有三个前提**
- zephyr-unlock 依赖 reqwest 0.13.5 时没关 default-features，所以 aws-lc-rs、rustls-platform-verifier 0.7 和 system-proxy 一定会被编译进来（feature 会合并，core-mobile 关不掉）。iOS/Android 上 aws-lc-sys 0.47 用 clang/NDK 能交叉编译；ohos（aarch64-unknown-linux-ohos）还没验证过，是最大风险。A 先在 CI 的 ohos job 里跑一次 `cargo build --features unlock`。如果编不过，只能请桌面端给 unlock crate 加 `default-features=false` 和 TLS 选项（要改 Zephyr 仓库，需要用户点头）。
- Android 的 platform-verifier 要先用 JNI 初始化。看过 reqwest 源码（async_impl/client.rs:750-790）：只有没设 `tls_certs_only` 时才会走 `Verifier::new`，而 `Probe::new` 接受一个 builder 工厂，所以平台验证器可以整个绕开：
  `Probe::new(|| Client::builder().proxy(p.clone()).tls_certs_only(ROOTS.clone()))`
  ROOTS 用 webpki-root-certs 转成 `reqwest::Certificate::from_der`，放进 OnceLock 缓存（工厂会被调两次）。三端写法一样，也不受用户自装 CA 影响。`.proxy()` 本身就关掉了系统代理。不用 `tls_backend_preconfigured`，因为它要求 rustls 版本严格一致，太脆。
- core-mobile 加可选 feature `unlock`（引入 tokio rt、zephyr-unlock），体积约增加 3–5 MB。NE 不链接这部分。

**2. 经单个节点出站：新增 Go 导出，不改运行配置**
- 不学桌面往运行配置里注入隐藏组：移动端运行配置只含场景引用的节点，reload 会打断隧道，NE 内存也紧。
- mihomo-mobile 新增 `zm_probe_listener_open(proxy_json, idle_ms)`：用 `adapter.ParseProxy` 建临时出站（与 zm_url_test 同一种定义），在 127.0.0.1:0 起一个带随机凭据的 SOCKS5 监听，只做 CONNECT，不支持 UDP，每个连接用 `p.DialContext` 出站。返回 `{"id","port","user","pass"}`。`zm_probe_listener_close(id)` 关闭；空闲超过 idle_ms 自动关。Rust 端用 `socks5h://user:pass@127.0.0.1:port`，域名在节点出口解析。
- 内存：`MAX_BODY` 16 MB × `MAX_IN_FLIGHT` 6，最坏约 96 MB，**Rust 探测必须在 App 进程跑**。iOS 的监听开在 NE 里（只做转发，内存小；与 §14.z④ 本地代理同理），用 provider message `probeOpen/probeClose` 控制。隧道未连接时先不提供（与 §14.w 一致）；第二期再考虑把 libzmihomo 链进 App。Android：监听在 VPN 进程，出站沿用自身包排除/protect。鸿蒙：`zm_set_socket_hook` 已覆盖这些出站。

**3. 契约 §24（v0.12，只追加）**
```
enum UnlockVerdict { available, restricted, partial, undetermined }
enum UnlockBasis { serviceResponse, officialList, inferred, none }
enum UnlockCategory { ai, streaming }
enum UnlockSurface { web, app, api, cli, ide, stream }
record UnlockSpec { id, name, category, surface }
record UnlockEvidence { request, observed }
record UnlockResult { id, name, category, surface, verdict, basis, region?, reason?, noteKey?,
  evidence: [UnlockEvidence], elapsedMs: UInt64, verifiedAt: String, ruleStale: Bool }
unlockCatalog() -> [UnlockSpec]
unlockProbeDefinition(nodeId) throws -> String        // 单节点 proxies JSON，同 latencyTestBatch
object UnlockRunner { new(); run(proxyUrl, ids: [String], perCheckMs: UInt32) throws -> [UnlockResult]  // 阻塞，平台放后台线程
                      cancel() }
recordUnlock(nodeId, results, nowMillis); unlockResults(nodeId, maxAgeMillis) -> [UnlockResult]
Go: zm_probe_listener_open / zm_probe_listener_close（签名写入 libzmihomo.h）
iOS provider message: probeOpen(defFile) -> {port,user,pass,id}; probeClose(id)
```
流程：unlockProbeDefinition → open → UnlockRunner.run → recordUnlock → close（finally 里关闭）。用阻塞 API 加 cancel，是为了不让 UniFFI async 和 napi 各自需要一套运行时。`noteKey` 的翻译直接复用桌面 i18n 的键。

**4. 分工**
- A：§24、core-mobile `unlock` 模块（含共享样本，对拍 tests/fixtures/contract/check-results.json）、Go 两个导出、ohos/iOS/Android 交叉编译 CI、THIRD_PARTY（webpki-root-certs 为 CDLA-Permissive-2.0，aws-lc 为 Apache-2.0/ISC）。
- B iOS / C Android / D 鸿蒙：provider message 或进程内调用、节点详情的「解锁检测」面板、Mock（同种子同结果）。
- 规则漂移：继续由桌面 unlock-drift.yml 每天检测，移动端跟着子模块升级同步，不另建工作流。
- Logo：SOURCES.md 写明这些是各品牌商标，**不受 Zephyr MIT 许可覆盖**，多家要求使用前先获许可（Netflix 还禁止把 N 放进容器）。移动端复制时要连同 SOURCES.md 一起带上，在 THIRD_PARTY_NOTICES 里注明「名义性使用、无关联」，遵守 `bare` 等展示规则。所有者 2026-12-29 决定与桌面一致直接使用，文件在 `contract/unlock-logos/`。
