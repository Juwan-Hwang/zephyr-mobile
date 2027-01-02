# ZephyrEngine 接口契约 v0.22

> 归属：A（Agent-Hark）。状态：**当前 v0.22**（v0 起只追加，变更记录见 §12），可按此开工。改动走 PR，并在看板 #1 @ iOS / Android。
> 来源：`design/prototype/`（数据与交互）、`design/notes/mobile-design-spec.md`（IA）、`design/notes/scale-architecture.md`（规模）。
> 两端实现：Swift `ZephyrKit.ZephyrEngine`（protocol）、Kotlin `:core-engine` `ZephyrEngine`（interface）。各有 `MockEngine`（按 `mock-spec.md` 生成，同种子同结果）与 `CoreEngine`（包 UniFFI，来自 `core-mobile/`）。

## 0. 总原则
1. **规模优先**：任何"列表"都不返回全量。节点/规则只给 **计数 + 分区索引 + 按需分页**。UI 不得假设能拿到全部条目。
2. **全部异步**：Swift `async throws` + `AsyncStream`；Kotlin `suspend` + `Flow`。实现保证线程安全，可在任意线程调用。
3. **ID 稳定**：`NodeId` 是 `UInt64`（Kotlin `Long`），同一订阅内跨更新保持不变（核心用 server+port+protocol 指纹；Mock 用 `region * 100_000_000 + index`）。
4. **时间**：毫秒 Unix 时间戳 `Int64`。**速率**：字节/秒 `Int64`。**流量**：字节 `Int64`。**延迟**：毫秒 `Int32`，`null` = 未测/缓存过期，`-1` = 超时。
5. **错误**：统一 `ZephyrError { code: ErrorCode, message: String }`，`ErrorCode` 见 §9。文案不由引擎给，UI 按 code 本地化；`message` 只用于日志。
6. 命名：下文用中性伪 IDL。Swift 用 lowerCamelCase 原样，Kotlin 同名。枚举值 Swift `.ruleMode`、Kotlin `RULE_MODE` 皆可，但**序列化名**以下文 snake_case 为准（fixtures / UniFFI 用）。

## 1. 连接与模式
```
enum ConnectionStatus { disconnected, connecting, connected, disconnecting, failed }
enum ProxyMode { rule, global, direct }

record ConnectionState {
  status: ConnectionStatus
  mode: ProxyMode
  since: Int64?            // 进入 connected 的时间
  globalNodeId: NodeId?    // mode == global 时的出口
  network: NetworkInfo?    // 当前网络
  error: ZephyrError?      // status == failed
}
record NetworkInfo { kind: wifi|cellular|ethernet|other, name: String?, trusted: Bool }

connectionState() -> Stream<ConnectionState>     // 立即发当前值，之后变化即发
connect() async throws                            // 平台层先启动 VPN/NE，再调此方法
disconnect() async throws
setMode(mode: ProxyMode) async throws
setGlobalNode(id: NodeId) async throws -> ExitChange
```

## 2. 流量与用量
```
record TrafficSample { at: Int64, upBps: Int64, downBps: Int64 }
record UsageSummary {
  todayBytes: Int64
  regionsToday: Int32        // "4 个地区"
  onlineMillisToday: Int64   // "6 小时在线"
  fastestLatencyMs: Int32?   // "38 ms 最快"
  hourly: [Int64]            // 24 个，今日每小时字节（"今日"图案用）
}
traffic() -> Stream<TrafficSample>     // 1 Hz；未连接时不发
recentTraffic(seconds: Int32) -> [TrafficSample]   // 迷你曲线回填，最多 300
usageToday() async -> UsageSummary
```

## 3. 场景（Scene，首页核心）
场景 = 按用途分的出口池（原型：AI / 视频 / 其他）。每个场景有候选池、当前节点、出口 IP、检测时间，以及"例外"（如 Claude 固定 US）。
```
enum SceneKind { ai, video, other, custom }
record Scene {
  id: String                 // "ai" | "video" | "other" | 自定义 uuid
  kind: SceneKind
  name: String               // "AI"
  available: Int32           // "9 个可用"
  selected: NodeSummary      // 当前出口节点
  exitIp: String?            // "198.51.100.7"
  source: auto|manual|subscription_group   // "订阅分组"
  testedAt: Int64?
  note: String?              // "Netflix 完整片库"
  exceptions: [SceneException]
}
record SceneException { app: String, node: NodeSummary }   // "Claude：US-Fixed-01"
record ExitChange {             // 用于"更改出口 IP？"确认弹层
  sceneId: String?              // null = 全局
  fromRegion: String, fromIp: String?
  toRegion: String,   toIp: String?
  affectedApps: [String]        // "GPT 和 Gemini"
  unchangedApps: [String]       // "Claude 保持不变"
}
scenes() -> Stream<[Scene]>
sceneCandidates(sceneId: String, region: String?) async throws -> [NodeSummary]   // 左右滑动切地区；按延迟排序，最多 50
previewSceneChange(sceneId: String, nodeId: NodeId) async throws -> ExitChange
applySceneChange(sceneId: String, nodeId: NodeId) async throws      // UI 需支持"撤销"：再 apply 旧节点
retestScene(sceneId: String) async throws -> Scene
```

## 4. 策略组（mihomo proxy-groups，"代理"页）
```
enum GroupType { select, url_test, fallback, load_balance, relay }
record PolicyGroup { name: String, type: GroupType, selected: String?, memberCount: Int32, testedAt: Int64? }
policyGroups() -> Stream<[PolicyGroup]>
groupMembers(group: String, offset: Int32, limit: Int32) async throws -> NodePage   // limit ≤ 500
selectInGroup(group: String, nodeId: NodeId) async throws
testGroup(group: String) async throws     // 只测该组，结果经 latencyUpdates 推送
```

## 5. 节点库（千万级）
```
record NodeSummary {
  id: NodeId
  name: String               // "东京 NTT IPLC 03 ×1.5"
  region: String             // ISO 3166 alpha-2，"JP"
  city: String?
  carrier: String?
  tag: String?               // IPLC|IEPL|BGP|家宽|原生
  protocol: String           // VLESS|Hy2|TUIC|SS|Trojan
  multiplier: Float?         // 1.5 / 0.5 / 2
  latencyMs: Int32?          // 只给缓存值
}
record RegionSection { region: String, name: String, count: Int64, rowOffset: Int64 }   // rowOffset 含分区头行
record NodeIndex { total: Int64, sections: [RegionSection], testedCount: Int64 }
record NodeQueryResult {
  query: String
  total: Int64
  sections: [RegionSection]        // 只含命中的分区，rowOffset 按结果重排
  highlights: [String]             // UI 高亮的词
  tookMicros: Int64
  token: Int64                     // 结果句柄，配合 nodeRows 分页
}
record NodePage { rows: [NodeSummary], offset: Int64, total: Int64 }

nodeIndex() async -> NodeIndex
queryNodes(query: String) async throws -> NodeQueryResult       // "" = 全部；绝不扫全表，见 mock-spec §3
nodeRows(token: Int64, offset: Int64, limit: Int32) async throws -> NodePage   // offset 为节点序号（不含分区头），limit ≤ 500
node(id: NodeId) async throws -> NodeDetail
testLatency(ids: [NodeId]) async          // 只测可见行（UI 停止滚动 400ms 后调用），≤ 100 个
latencyUpdates() -> Stream<[LatencyUpdate]>
record LatencyUpdate { id: NodeId, latencyMs: Int32, at: Int64 }
record NodeDetail { summary: NodeSummary, server: String (已脱敏), port: Int32, subscription: String, extra: Map<String,String> }
```
UI 约定：虚拟列表总行数 = `total + sections.count`（每个分区一行头）。行号→(分区, 序号) 用 `rowOffset` 二分。

## 6. 规则
```
enum LayerKind { override, subscription, domain, ip }
record RuleLayer { index: Int32, kind: LayerKind, name: String, count: Int64, note: String, updatedAt: Int64? }
record RuleStats { total: Int64, layers: [RuleLayer], compiled: Bool, diskBytes: Int64 }
record RuleTrace {
  input: String
  isIp: Bool
  layerIndex: Int32?          // null = 落到 MATCH（第 layers.count+1 层"其余流量"）
  rule: String                // "DOMAIN-SUFFIX,github.com" | "MATCH"
  ruleNo: Int64?              // 该层内序号，"#41"
  policy: String              // "DIRECT" | "REJECT" | 场景 id
  scene: Scene?               // policy 是场景时
  exitIp: String?
  tookMicros: Int64
}
ruleStats() async -> RuleStats
testRule(input: String) async throws -> RuleTrace     // 域名或 IPv4/IPv6；O(len)
```

## 7. 订阅与配置
```
record Subscription {
  id: String, name: String, url: String? (脱敏)
  nodeCount: Int64
  usedBytes: Int64?, totalBytes: Int64?, remainingBytes: Int64?
  expiresAt: Int64?
  updatedAt: Int64?
  autoUpdateHours: Int32
  lastDiff: SubscriptionDiff?
}
record SubscriptionDiff { addedNodes: Int64, removedNodes: Int64, ruleChanges: Int64, overridesKept: Bool, scenesRetested: Bool }
enum ImportSource { url, clipboard, qr, file }
subscriptions() -> Stream<[Subscription]>
subscriptionsSummary() async -> { count: Int32, totalNodes: Int64 }      // "其他 212 个 · 13,098,480 个节点"
importSubscription(source: ImportSource, payload: String) async throws -> Subscription   // file 时 payload = 文件内容
previewUpdate(id: String) async throws -> SubscriptionDiff      // "更新前显示更改"
updateSubscription(id: String) async throws -> SubscriptionDiff
updateAll() async throws -> [SubscriptionDiff]
deleteSubscription(id: String) async throws
```

## 8. 连接、日志、设置
```
record ConnectionInfo { id: String, host: String, app: String?, scene: String?, node: String, upBytes: Int64, downBytes: Int64, startedAt: Int64 }
activeConnections() -> Stream<[ConnectionInfo]>     // 最多 200 条最新
closeConnection(id: String) async throws
closeAll() async throws

enum LogLevel { debug, info, warning, error }
record LogLine { at: Int64, level: LogLevel, message: String }
logs(minLevel: LogLevel) -> Stream<LogLine>

record Settings {
  onDemand: Bool, trustedWifi: [String], disconnectOnTrusted: Bool
  localProxyPort: Int32, localProxyAuth: Bool, localProxyEnabled: Bool = false   // §14.z
  testOnWifiOnly: Bool, latencyTtlHours: Int32
  autoUpdateHours: Int32, updateOnWifiOnly: Bool, showChangesBeforeUpdate: Bool
  dns: DnsSettings, tun: TunSettings
  accent: blue|green|orange|pink, appearance: system|dark|light
  shareAnonymousPattern: Bool     // "图案由今天的流量生成，不含节点名称与 IP"
}
settings() -> Stream<Settings>
updateSettings(patch: Settings) async throws    // 全量写回
storage() async -> { nodesBytes: Int64, rulesBytes: Int64, freeBytes: Int64 }
```

## 9. 命令搜索（首页"搜索或输入指令"）
```
enum CommandKind { switch_node, switch_mode, open_node_query, test_rule, open_page, toggle_connection }
record CommandSuggestion { kind: CommandKind, title: String, subtitle: String?, payload: String }
commandSuggestions(input: String) async -> [CommandSuggestion]   // ≤ 8 条；空输入给"建议"
```
mock 规则：输入像域名/IP → test_rule；匹配地区/城市/运营商/标签 → open_node_query + 最快节点 switch_node；"全局/规则/直连" → switch_mode。

## 10. ErrorCode
`not_running, vpn_permission_denied, network_unavailable, subscription_invalid, subscription_fetch_failed, node_not_found, scene_not_found, group_not_found, rule_input_invalid, core_crashed, storage_full, cancelled, internal`

v0.1 追加：`stale_token`（查询句柄已淘汰，UI 重新 queryNodes 即可，不提示用户）、`subscription_not_found`（删除/更新不存在的订阅）。

## 11. 平台层（不在引擎内）
- iOS：NEPacketTunnelProvider 里把 tun fd 交给核心（mihomo 以库嵌入，**禁止 Process()**）；App 与扩展经 App Group + Darwin notify 通信；引擎在 App 侧是扩展的代理。
- Android：VpnService 建 tun，fd 经 `inject_tun_fd` 交核心；前台服务常驻通知；QS Tile 与 Glance 读 `connectionState()`。
- 小组件/实时活动/控制中心只读：`ConnectionState`、`TrafficSample`、当前场景摘要。

## 12. 版本
- v0（2026-11-06）首版。后续加字段只追加、不改名；破坏性改动升 v1 并在看板公告。
- v0.1（2026-11-06 14:20）追加 §13：类型命名、Dns/Tun 设置、stale_token / subscription_not_found、IPv6 规则测试、连接轨迹。
- v0.2（2026-11-06 15:35）追加 §14：core-mobile 真实实现（UniFFI `MobileCore` / `MihomoClient`）的同步形态与平台包装约定。（2026-12-29 补记）
- v0.3（2026-11-14）追加 §15：导入载荷 / 桌面同步二维码格式（parseImportPayload）。
- v0.4（2026-11-18）追加 §16：发版审计（#209）的契约补定义——网络与路由、错误码映射、设置默认值、指令语义、格式与无障碍、本地代理凭据、日志级别、订阅拉取、平台差异登记。只追加，不改名。
- v0.5（2026-11-21）追加 §17：鸿蒙（HarmonyOS，角色 D，#241）列——§11 平台层、§16.a②④⑤、§16.f、§16.i④ 的鸿蒙行为，鸿蒙平台差异（无控制中心磁贴、无实况窗、无换图标），导航结构与内部深链的决定。只追加，不改名。
- v0.6（2026-11-21）追加 §18：设计评审执行——`NodeIndex.reachableCount`（可选）与节点页头部判断句、状态文字术语（状态不只靠颜色）、三端（含鸿蒙）列。只追加，不改名。
- v0.7（2026-11-22）追加 §19：场景漏斗 `sceneFunnel`（首页场景卡迷你漏斗按场景取数，回应 #1 J-1），三端（含鸿蒙）列。只追加，不改名。
- v0.8（2026-11-25）追加 §20：内核地理数据——`zm_start` 前置检查（有界下载、`geodata missing:` 错误、`zm_set_geodata_timeout`）、`runtimeConfig` 的 `geox-url` 镜像默认值、`seedKernelGeodata`、安装包分发快照。只追加，不改名。
- v0.9（2026-11-26）追加 §21：Android 非 root 起 TUN 不再读 packages.xml（mihomo 补丁）。（2026-12-29 补记）
- v0.10（2026-11-26）追加 §22：`setActiveSubscription`（订阅列表点选设为生效订阅）；U27 修订——折叠的「错误详情」可显示经 `redactDiagnostic` 脱敏的原文。只追加，不改名。
- v0.11（2026-11-27）追加 §23：默认 DNS fallback 改为空（旧默认按空处理）；Android 上进程识别一律关；`runtimeConfigNotes`（订阅保留的解析 / 嗅探键，排障日志用）。只追加，不改名。
- v0.12（2026-12-28）追加 §24：解锁检测（AI / 流媒体），复用桌面 zephyr-unlock；core-mobile 可选 feature `unlock`、`UnlockRunner`、mihomo-mobile `zm_probe_listener_open/close`。只追加，不改名。
- v0.12（2026-12-28）追加 §25：规则模式 DNS 分流防泄漏（移植桌面 `runtime_dns.rs`；用户 fallback 非空时境外 DoH 升为 nameserver + `respect-rules`，国内走 `nameserver-policy` `#DIRECT`）、`RuntimeOptions.kernelHome`（可选）、订阅 `respect-rules` 缺 `proxy-server-nameserver` 时补上、JSON 格式 Clash 订阅、`<<` 继承的 DNS 键可被覆盖。只追加，不改名。
- v0.13（2026-12-29）追加 §26：订阅覆写脚本（JS，复用桌面 clash-prism-script 0.3.1 / QuickJS）——`setOverrideScript` / `overrideScript` / `overrideScriptStatus` / `testOverrideScript` / `undoOverrideScript` / `overrideScriptSupported`，订阅物化时执行，脚本改不了 dns / tun / mode / 控制面，内存 32 MB、3 秒，无跨运行 KV；ErrorCode += `override_invalid`；core-mobile 可选 feature `script`（默认开，鸿蒙默认构建不带）。只追加，不改名。
- v0.14（2026-12-29）追加 §27：内核选择（3.0 多内核）——`KernelKind`（mihomo 默认 / singbox）与设置项 `kernel`、能力矩阵 `KernelCaps` / `availableKernels`、`zs_*` C 导出（默认构建为桩）、sing-box clash_api 控制面（loopback TCP + secret）、`runtimeConfigFor` / `RuntimeConfig`、不支持节点的处理、ErrorCode `kernel_unavailable` / `kernel_unsupported`、构建变体 `--with-singbox` / `ZEPHYR_KERNELS`。只追加，不改名。
- v0.15（2026-12-29）追加 §28：WebRTC 防泄漏（移植桌面 92b2d229 `inject_webrtc_leak_protection_rules`）——`RuntimeOptions.webrtcLeakProtection`（默认 false），开启时 `rules` 最前面插入 STUN UDP 3478 / 19302 走代理目标的两条规则；设置项 `webrtcLeakProtection`（§16.c 追加一行，热重载）。只追加，不改名。
- v0.16（2026-12-29）追加 §29：后台订阅更新后的重载条件（移植桌面 f157078f）——`SubscriptionDiff.contentChanged` / `isActive`（可选，UniFFI 默认 false），隧道运行中仅当（`isActive && contentChanged`）或重新生成的运行配置文本与当前不同才 `reloadConfig`；三端列。只追加，不改名。
- v0.17（2026-12-29）追加 §30：§27 补充——sing-box 平台回调 C ABI（`zs_set_platform` / `zs_update_interfaces` / `zs_update_default_interface`），`zs_start` 的 `tun_fd` 经平台回调交给 sing-box（§27.c 第二步）。只追加，不改名。
- v0.18（2027-01-01）追加 §27.i：§27.e 过渡期结束——vendor/zephyr 升到 Zephyr main `aba42c72`，core-mobile 接桌面 `zephyr-kernel` sing-box 渲染管线：`runtimeConfigFor` / `kernelCaps` / `singboxRendererAvailable` 落地，与 27.b / 27.e 草案的差异与已知限制。
- v0.19（2027-01-01）追加 §27.j：sing-box 对真实订阅可用——`MobileCore.singboxResources` / `runtimeConfigForWith`（平台拉取 proxy-providers、RULE-SET、GEOIP / GEOSITE 规则集正文交回 core）、`KernelResource` / `KernelResourceKind` / `KernelResourceBody` / `KernelFile`、`RuntimeConfig.files`（附件由平台写进 `home_dir`）；sing-box 下 DNS 上游只用第一个（fallback 同理，渲染器仍拒绝则去掉），写进 `notes`。只追加，不改名。
- v0.20（2027-01-01）追加 §27.k：sing-box 下不用 fake-ip——`kernel = singbox` 时 core 把生效 `dns.fake_ip` 改为 false（real-ip），`notes` 记 `dns: singbox uses real-ip (fake-ip off)`；订阅常见的无 `no-resolve` 的 `GEOIP,CN,DIRECT` 等 IP 规则因此可用（27.j「仍不支持」第 2 条取消）。mihomo 不变。无接口变化。只追加，不改名。
- v0.21（2027-01-01）追加 §27.l：iOS 合并变体放开——所有者取消 PacketTunnel 内存实测，`tools/build-mihomo.sh ios` 接受 `ZEPHYR_KERNELS=mihomo,singbox`（27.g/27.h 的 iOS 门控取消）；`zs_set_platform` 的 TUN 接口名在 iOS 用 `getsockopt(fd, SYSPROTO_CONTROL, UTUN_OPT_IFNAME)`。CI 新增非阻塞 `ios-singbox`。无接口变化。只追加，不改名。
- v0.22（2027-01-02）追加 §27.m：vendor/zephyr 升到 Zephyr main `13f8c76d`（#2990）——`.srs` 按内容解析并可用于 `RULE-SET`；TCP-only `MATCH` 兜底改为插入 UDP 拒绝后照常渲染并记 note。无接口变化。只追加，不改名。

## 13. v0.1 追加（2026-11-06 14:20，只追加不改名）
采纳 iOS NOTES-K 的命名，两端照此：

```
// 原匿名类型命名
enum NetworkKind { wifi, cellular, ethernet, other }
enum SceneSource { auto, manual, subscription_group }
enum Accent { blue, green, orange, pink }
enum Appearance { system, dark, light }
record SubscriptionsSummary { count: Int32, totalNodes: Int64 }
record StorageInfo { nodesBytes: Int64, rulesBytes: Int64, freeBytes: Int64 }

// Settings 内未展开的两项
record DnsSettings { fakeIp: Bool, nameservers: [String], fallback: [String], ipv6: Bool }
enum TunStack { system, gvisor, mixed }
record TunSettings { stack: TunStack, mtu: Int32, ipv6: Bool, strictRoute: Bool }
```
默认值（Mock 与首次启动一致）：`DnsSettings(fakeIp: true, nameservers: ["https://dns.alidns.com/dns-query", "https://doh.pub/dns-query"], fallback: [], ipv6: false)`（v0.11 起 fallback 默认空，见 §23.a），`TunSettings(stack: gvisor, mtu: 9000, ipv6: false, strictRoute: true)`。iOS NE 默认 gvisor；Android 同。

### 规则测试与 IPv6
- 输入 IPv6 字面量（含 `[...]`）按 IP 处理：域名层（1–5）跳过，只走 IP 层（IP-CIDR6/GEOIP）与 MATCH。fixtures 无样本；Mock 落到 MATCH 即正确。
- core-mobile 的 IP 层同时支持 IP-CIDR 与 IP-CIDR6（压平区段 + 二分），`[...]` 包裹的输入同样识别。

### 连接轨迹（原型 trace sheet：规则 → 场景 → 节点 → 出口 + 本次覆写）
```
record ConnectionTrace {
  host: String                 // "claude.ai"
  lastSeenAt: Int64            // "3 秒前"
  connections: Int32           // "17 个连接"
  totalBytes: Int64            // "2.1 MB"
  rule: String                 // "DOMAIN-SUFFIX,claude.ai"
  ruleSource: String?          // "Nebula Cloud"（规则集/订阅名；Zephyr 覆写 = "Zephyr 覆写"）
  scene: String?               // 场景 id，直连 = null
  sceneSource: String?         // "Zephyr 优选"
  node: NodeSummary?           // 直连 = null
  via: String?                 // "US Fixed IP · 固定"
  exitIp: String?, exitRegion: String?, exitStableDays: Int32?   // "203.0.113.24 美国 · 7 天未变化"
  override: TraceOverride?     // 当前生效的覆写
}
enum TraceTarget { unchanged, direct, scene }     // 分段：不变 / 直连 / 视频 / 其他…（scene 时带 sceneId）
record TraceOverride { target: TraceTarget, sceneId: String?, persistent: Bool }
recentHosts(limit: Int32) -> Stream<[ConnectionInfo]>        // "最近连接"，按 host 聚合，最多 limit（≤ 50）
connectionTrace(host: String) async throws -> ConnectionTrace // host 无记录 → node_not_found
overrideHost(host: String, target: TraceTarget, sceneId: String?, persistent: Bool) async throws
// persistent = false 只影响本次（直到该 host 的连接全部关闭）；true 写入 Zephyr 覆写层（规则第 1 层），订阅更新时保留
```
iOS 不提供发起连接的 App，`ConnectionInfo.app` 在 iOS 恒为 null，UI 显示"仅显示域名"说明。

Mock 固定值（与原型 9:41 一致）：最近连接 5 条 —— claude.ai（AI · US-Fixed-01 · 2.1 MB）、nflxvideo.net（视频 · 香港 HKT · 184 MB）、gemini.google.com（AI · 新加坡 02 · 640 KB）、github.com（其他 · TW-Fixed-01 · 12 MB）、qq.com（直连 · 3.4 MB）；claude.ai 的轨迹见上方注释中的原型文案（17 个连接、3 秒前、出口 203.0.113.24 美国 7 天未变化）。

## 14. v0.2 追加（2026-11-06 15:35，core-mobile 已实现，只追加）
真实实现在 `core-mobile`（UniFFI，`MobileCore` / `MihomoClient`），绑定见 `core-mobile/bindings`。与 §3/§5/§7/§8 的 Stream/async 形态不同：核心是同步调用，平台层自己包成 Stream/async 并放后台线程。B/C 的 MockEngine 继续按 §1–§13 的形态，真实引擎适配层把两者对上。

### 订阅（§7 的真实形态：平台拉取，核心解析）
```
record FetchedSubscription { body: String, userinfo: String?, nowMillis: Int64 }   // userinfo = 原样的 subscription-userinfo 头
subscriptionFetchUrl(id) -> String?          // 平台用它发请求（SSRF/DNS 校验在平台层）
dueSubscriptions(nowMillis) -> [String]      // 到期需自动更新的 id
importSubscription(name, url?, fetched, autoUpdateHours, progress?) -> Subscription
previewSubscriptionUpdate(id, fetched) -> SubscriptionDiff   // 改名不算增删；空列表拒绝覆盖
updateSubscription(id, fetched, progress?) -> SubscriptionDiff
deleteSubscription(id); subscriptions(); subscriptionsSummary()
```
正文规整、URL/名称校验、URL 脱敏复用桌面 zephyr-core（base64 解码、short-id 加引号、控制面字段清洗）。

### 延迟与优选（§5 补充）
```
record LatencySample { id: NodeId, ms: Int32 /* -1 超时 */, at: Int64 }
record RankedNode { row: NodeRow, latencyMs: Int32, testedAt: Int64, score: Double }   // ⚠ score 为新增字段（破坏性）
recordLatencies([LatencySample]); cachedLatencies([NodeId], nowMillis, maxAgeMillis) -> [Int32?]
fastestNodes(query, limit, nowMillis, maxAgeMillis) -> [RankedNode]   // 桌面 smart_selector 打分：P90 + 成功率 + 稳定性
```

### 运行时配置
```
record RuntimeOptions { dns, tun, mode, controllerSocket, findProcess, logLevel }
runtimeConfig(subscriptionId, RuntimeOptions) -> String   // mihomo YAML，交给 zm_start / zm_reload
```
控制入口只有 `external-controller-unix`（无 TCP 端口）；TUN 用系统 fd，auto-route 关。场景组、例外组、覆写规则在这里注入。

### 场景（§3 的真实形态）
```
scenes(nowMillis) -> [Scene]        // Scene 增加 group（mihomo 组名）、selectedLatencyMs、exitRegion；selected 可空（未选=不接管流量）
sceneCandidates(sceneId, region?, nowMillis) -> [RankedNode]   // region 空 = 当前节点地区；≤50，24h 内测过
previewSceneChange(sceneId, nodeId) -> ExitChange              // toIp 恒 null（连上才知道）
applySceneChange(sceneId, nodeId, nowMillis) -> SceneApply
record SceneApply { needsReload: Bool, group: String, member: String, previous: NodeId? }
  // needsReload=false：MihomoClient.selectInGroup(group, member) 即可（热备成员，零中断）
  // needsReload=true ：runtimeConfig + zm_reload
  // 撤销 = applySceneChange(sceneId, previous)
reportSceneExit(sceneId, ip, region?, testedAt)    // 平台测得出口后回填
setSceneException(sceneId, appId, nodeId?)         // "Claude：US-Fixed-01"；nodeId=null 删除；需重载
sceneForHost(host) -> String?
```
内置应用目录（appId）：chatgpt、claude、gemini、perplexity、grok（AI）；netflix、youtube、disney、max、primevideo（视频）。
规则顺序：Zephyr 覆写 → 场景例外 → 场景应用域名 → 订阅规则；"其他"场景选了节点时接管 MATCH。

### 覆写（§13 overrideHost 的真实形态）
```
overrideHost(host, target, sceneId?, persistent)   // target=unchanged 即清除；persistent=false 不落盘（进程内有效）；需重载
hostOverride(host) -> HostOverride?
```
多条覆写的优先级：同一 host 后写为准；不同 host 按**最长后缀**匹配（`api.example.com` 压过 `example.com`），与写入顺序无关。扩展重载后重放会话级（persistent=false）项不会改变结果。

### MihomoClient（§4、§8、§13 轨迹的数据源，unix socket REST）
```
MihomoClient(socketPath)
version(); policyGroups(); groupMembers(group, offset, limit ≤500); selectInGroup(group, member)
testGroup(group, url, timeoutMs); activeConnections(limit ≤200); recentHosts(limit); hostTrace(host)
closeConnection(id); closeAllConnections(); setMode(mode)
```

### 存储
`storageInfo() -> StorageInfo { nodesBytes, rulesBytes, subscriptionsBytes, cacheBytes }`（§13 的 freeBytes 由平台层取）。

### 错误码追加
`not_running`（mihomo 未运行或 socket 不通）。`scene_not_found` 已在 §10。

### 场景自动切换（v0.2 追加）
```
record FailoverPolicy { enabled: Bool, threshold: UInt32 /* 默认 3 */, cooldownSecs: UInt64 /* 默认 30 */ }
failoverPolicy() -> FailoverPolicy; setFailoverPolicy(FailoverPolicy)   // threshold/cooldown 为 0 → invalid
reportSceneProbe(sceneId, success, nowMillis) -> SceneFailover?
record SceneFailover { failed: NodeRow, failureCount: UInt32, apply: SceneApply }   // apply.needsReload 恒 false → selectInGroup
```
平台对每个已选节点的场景定期探测出口（或连接失败时）上报；返回非空即已切换，UI 提示"AI 出口已自动切换到 xx（撤销）"。

### 规则层 0 由核心保留（v0.2 追加）
`rules/000.zr` = 第 1 层"Zephyr 覆写"，核心在 overrideHost / setSceneException / 首次 applySceneChange 后自动重编并热加载，内容与 runtimeConfig 前插的规则一致；策略写场景 id（"ai"）或 DIRECT。平台编译自己的层请从索引 1 开始。

### §14.x iOS 隧道配置交接（2026-11-07 追加）

- iOS 的 PacketTunnel 不链接 Rust 核心（NE 约 50 MB 内存上限）。App 在 `startVPNTunnel` 之前调用 `runtimeConfig`，`TunConfig.fileDescriptor = -1`，结果原子写到 App Group `core/config.yaml`。
- 扩展拿到 utun fd 后，把唯一一行 `file-descriptor: -1` 替换为真实 fd，再 `zm_start(home=App Group/core, yaml, ctl=App Group/zm.sock)`。找不到哨兵视为配置缺失（`subscription_invalid`）。
- 模式切换：扩展改 YAML 顶层 `mode:` 行后 `zm_reload`，不重建 TUN。
- 订阅更新或场景切换需要重载时，App 先重写 `config.yaml`，再发 `TunnelRequest.reloadConfig`。
- 实时数据（策略组、连接、延迟）：App 经 `MihomoClient(socketPath: App Group/zm.sock)` 读取。

### §14.y 场景自动切换不碰 AI（2026-11-07 追加）

- `reportSceneProbe` 对 kind=AI 的场景恒返回 null，接受上报但不计入失败计数、不自动更换出口（2026-11-08 对齐代码：在计数前返回）。依据：原型 index.html 672–675，AI 出口 IP 只能在用户确认后更改。
- 应用例外（如 Claude 固定出口）不属于场景的 `selected`，任何自动逻辑都不修改。
- 平台对 AI 场景只提示「出口无响应，出口 IP 不会自动更换」。视频、其他、自定义场景照旧在热备内切换。

### 14.z 契约缺口补齐（2026-11-08，回应 B 的 ①–④，只追加）

**① 场景按服务健康**：`Scene.services: [ServiceHealth{appId, name, ok, checkedAt}]`，按内置应用目录顺序；未探测过的服务不出现，空数组 = 不显示服务行。
- 核心：`sceneProbeTargets(sceneId) -> [ProbeTarget{appId, name, url}]`（AI：ChatGPT / Claude / Gemini；视频：Netflix / YouTube；其他：无）；`reportSceneService(sceneId, appId, ok, nowMillis)`。上报只记录，**不触发切换**（AI 出口仅用户确认后更改，§14.y）。
- 出口：`sceneExitProbe(sceneId) -> String?`（Cloudflare trace：AI 用未设例外的 chatgpt.com / claude.ai，其他用 cloudflare.com；视频与自定义为 null）；平台把响应正文交给 `reportSceneTrace(sceneId, body, nowMillis) -> ip`，核心解析 `ip=` / `loc=` 回填 `exitIp` / `exitRegion`（地区代码）/ `testedAt`。
- 平台 `retestScene`：**仅隧道已连接时**经 VPN 探测（请求按域名走规则，测到的就是该服务真实出口，含应用例外）；HEAD 6 s 超时；有响应且状态 <500 且 ≠403 为 ok。未连接只返回缓存。

**② `setSceneSource(sceneId, source)`**：核心 `setSceneSource(sceneId, source, nowMillis) -> SceneApply?`。`auto`（优选）：立即换到延迟缓存里最优节点（当前地区优先，无选择时全库），返回动作由平台执行（needsReload → 重写配置 + reloadConfig；否则 selectInGroup），已最优或无测速数据返回 null；`source` 保持 auto。`manual` / `subscriptionGroup`：只记录。

**③ 写覆写**：平台接口补 `overrideHost(host, target: unchanged|direct|scene, sceneId?, persistent)`（§13 已有核心实现）。隧道运行中平台随后重写配置并 reloadConfig。

**④ 本地代理**：`Settings.localProxyEnabled: Bool`（默认 false，旧数据无此键按 false）。`RuntimeOptions.localProxy: LocalProxy{port: UInt16, auth: "user:pass"?}?`（默认 null）→ `mixed-port` + `bind-address: 127.0.0.1` + `allow-lan: false`（+ `authentication`）；端口 <1024 忽略。凭据由平台本机生成并保存（iOS：`CoreEngine.localProxyCredential()`，形如 `zephyr:<24 位随机>`），设置页展示给用户。

### 14.w 节点详情与按需测速（2026-11-08，只追加）

- 核心 `nodeDetail(id) -> NodeDetail{row, server(脱敏), port, subscription, extra, latencyMs?, latencyAt?}`；extra 只含 network / tls / sni / servername / udp / flow / plugin / cipher / alpn / client-fingerprint，**不含**密码、uuid、私钥。
- 测速：节点库上千万条，运行配置只放场景引用的节点，所以 `testLatency` 不走 mihomo REST。流程：核心 `latencyTestBatch(ids ≤ 512) -> JSON`（name = id 十六进制）→ mihomo-mobile `zm_url_test(json, url, timeoutMs, concurrency)` 临时建出站测 → 核心 `recordUrlTest(resultJson, nowMillis) -> [LatencySample]` 入缓存，平台推 `latencyUpdates`。
- iOS：在扩展里跑（provider message `urlTest(file, url, timeoutMs)`，定义写 App Group core 目录文件，结果在 `TunnelResponse.payload`）；隧道未连接时暂不测（App 进程未链接 mihomo，待定）。Android：VPN 进程或 App 进程直接调 `zm_url_test`（不依赖 zm_start）。
- `nodeIndex.testedCount` = 核心 `testedCount(nowMillis, maxAgeMillis)`（24 h 内有结果的节点数，含超时）。
- 日志（§8 logs）：mihomo-mobile `zm_logs(since, minLevel, limit)` 返回嵌入进程内环形缓冲（500 条）里序号 > since 的行（`{"seq","lines":[{seq,level,msg,at}]}`）。iOS 经 provider message `logs(since, minLevel, limit)`，1 Hz 增量；扩展重启（seq 变小）从 0 重拉。Android 直接调用。
- 出站防回环（鸿蒙，可选给其他端）：mihomo-mobile `zm_set_socket_hook(fn, ctx)`，`fn(ctx, fd, network)` 在每个出站 TCP 拨号 / 出站 UDP 建立后、connect 前同步回调（含 DNS、`zm_url_test`）。返回 0 放行，非 0 该连接以错误结束（fail-closed，不退回默认路由）。fd 只在回调期间有效、不得 close；`network` 为 `tcp4/tcp6/udp4/udp6`。签名 `void zm_set_socket_hook(zm_socket_hook_fn fn, void* ctx)`（`typedef int (*zm_socket_hook_fn)(void*, int, const char*)`，在 `libzmihomo.h` 中声明）。可在 `zm_start` 前后任意时刻装卸（线程安全，与进行中的拨号无竞争），传 NULL 卸载、卸载后放行。进程内首次装上后，mihomo 就一直忽略 `interface-name` / `routing-mark`，直到进程退出。iOS / Android 不装（iOS 由 NE 自动排除、Android 用 `protect`/`addDisallowedApplication`）。
- 鸿蒙 core 绑定（`apps/harmony/native/core-ohos`，napi-ohos 薄层，替代 UniFFI）：每个导出一对一转发上面的 UniFFI 导出，JS 名用同名 camelCase（`MobileCore`、`subscriptionsSummary` …），类型声明手写在 `index.d.ts`。仅鸿蒙有的辅助导出：`version()`（core-ohos 包版本）、`greeting()`（链接探针，转发 `core_greeting`）。`tools/check-contract-exports.mjs` 检查：每个 `#[napi]` 要么转发同名 UniFFI 导出、要么写进本契约，且 `index.d.ts` 都有声明。
- 鸿蒙关闭 mihomo 回环检测：它用 netlink 列网卡，OHOS 上报 `netlinkrib: permission denied`。mihomo 在库加载（Go init）时读环境变量，所以 native 层须在 dlopen `libzmihomo.so` **之前** `setenv("DISABLE_LOOPBACK_DETECTOR", "1", 1)`；防回环改由 `zm_set_socket_hook` 逐 socket 绑物理网络负责。
- 全局出口（§1 setGlobalNode）：核心 `previewGlobalChange(nodeId) -> ExitChange`（sceneId=null，影响全部应用）、`setGlobalNode(nodeId) -> SceneApply`（group 恒为 "GLOBAL"；节点此前不在配置里时 needsReload）、`globalNode()`、`clearGlobalNode() -> NodeId?`（回滚用：首次设置失败时没有原节点可恢复，清空并返回原出口）。平台：needsReload 先重写配置并 reloadConfig，然后**总是** selectInGroup("GLOBAL", member)。
- 场景来源回滚：`setSceneSourceQuiet(sceneId, source)` 只记录来源，不触发 Auto 换点（`setSceneSource(Auto)` 会立即换到最优节点，不能用来回滚）。
- 场景选择回滚（2026-12-29 追加，答 D #367）：`clearSceneSelection(sceneId) -> NodeId?` 把场景清回"未选"（选中节点、热备、出口回填清空，来源不动），返回原选中节点；场景不存在报 Invalid / NotFound（同 `applySceneChange`）。首次 `applySceneChange` 失败（`previous == null`）时用它回滚，再 `setSceneSourceQuiet(原来源)`；已连接时平台重写配置并 reloadConfig。
- 今日用量（§2 usageToday，iOS）：扩展按 mihomo 累计计数写 App Group/core/usage.json（UsageLedger：24 小时桶、在线毫秒，计数器归零按重启处理，跨天清零），App 只读；regionsToday = 当前各场景/全局出口的不同地区数；fastestLatencyMs = 24 h 内最快节点。
- 命令搜索（§9）：平台用真实引擎实现同一套规则（testRule / queryNodes / fastestNodes），不再依赖 mock。
- 订阅规则层：核心在导入/更新/删除订阅后自动把生效订阅（列表第一个，与运行配置同源）的 rules 编译为第 2 层"订阅规则"（rules/001.zr），MATCH 去向作为最终策略；第 1 层"Zephyr 覆写"恒存在（可为空），层序号稳定。此前订阅规则未进入 testRule / ruleStats，属缺陷。
- 进程重启（2026-11-25 追加）：`MobileCore(dataDir)` 构造时从 `rules/` 恢复已编译的全部层（最终策略取生效订阅的 MATCH），重启后 `ruleStats` / `testRule` 与重启前一致，平台无需在启动时补调任何接口；单个层文件损坏时跳过该层。此前重启后 `ruleStats().total == 0`，直到下次导入/更新订阅，属缺陷。
- 规则集（规则页第 3 层起）：核心 `ruleProviders(nowMillis) -> [RuleProvider{name, url, behavior, format, intervalSecs, policy, layerIndex, ruleCount?, updatedAt?, due}]`（生效订阅里被 RULE-SET 引用的 http 规则集，按首次引用顺序，layerIndex = 2 + 位置）；平台拉正文后 `compileRuleProvider(name, body, nowMillis) -> RuleLayerInfo`（mrs 格式暂不支持）。层说明按 interval：每小时 / 每天 / 每周 / 每月 / 手动更新。订阅变化后过期层自动删除。iOS：导入/更新订阅后后台刷新到期规则集（`refreshRuleProviders(force:)`）。GEOIP / GEOSITE 规则行暂不编译（mihomo 路由不受影响）。

### 14.v GEOSITE / GEOIP 层（2026-11-08，只追加）
- 规则页在规则集层之后追加订阅里 `GEOSITE,<code>,<policy>` / `GEOIP,<code>,<policy>` 对应的层，名称 `geosite:<code>` / `geoip:<code>`（小写），说明「规则集 · 每周更新」。
- core：`geoSources(nowMillis) -> [GeoSource{kind: geosite|geoip, url, path, codes, due}]`。url 取订阅 `geox-url`（仅 https），否则 MetaCubeX meta-rules-dat latest。任一分类未编译或最旧一层满 7 天即 due。
- 平台把 dat 下载到 `path`（失败不覆盖旧文件），再调 `compileGeo(kind, nowMillis) -> UInt32`（编译的层数）。核心只读映射 dat，只抽取用到的分类；Regex 域名跳过；带 reverse_match 的 geoip 分类跳过。
- 层序号接在规则集之后；订阅变化时与规则集一起清理过期层。
- iOS：`refreshRuleProviders` 末尾自动执行。Android：导入/更新订阅后同样调用 geoSources → 下载 → compileGeo。

### 14.u 未连接时的测速（2026-11-08，只追加）
- 隧道已连接：照旧 `latencyTestBatch` → 扩展/服务内 `zm_url_test` → `recordUrlTest`（经代理的真实 URL 测试）。
- 隧道未连接：`tcpPingTargets(ids ≤ 512) -> [TcpTarget{id, host, port}]`，平台在 App 进程内并发（建议 32）测 TCP 握手，超时 3 s 记 -1，用 `recordLatencies` 写回并推 latencyUpdates。host 不脱敏，仅进程内使用、不展示。基于 UDP 的协议（hysteria/hysteria2/hy2/tuic/wireguard/wg）不返回目标，保持「未测」（UI 在 testLatency 返回后把没有结果的节点退回未测）。握手名额进程级共享。
- 两种结果写入同一延迟缓存，最新一次覆盖；握手时间不含代理协议开销，UI 不区分。

### 14.t 规则页层名与原型对齐（2026-11-09，只追加）
- 第 1 层：名称「Zephyr 覆写」，说明「在订阅之上」（此前说明为「订阅更新时保留」）。
- 第 2 层：名称为生效订阅的名称（如「Nebula Cloud」），说明「订阅规则」，kind = subscription（此前名称与说明对调）。订阅名为空时名称回退为「订阅规则」。平台识别订阅层应看 kind，不看名称。
- 已有安装在下次导入/更新/删除订阅（或场景变更重建覆写层）时自然更新为新文案。

## 15. v0.3 追加（2026-11-14 02:50，core-mobile 已实现，只追加）：导入载荷 / 桌面"同步到手机"二维码
回应 iOS REVIEW-Q2 X-P1-11。§7 `ImportSource.qr / clipboard` 的 payload 不再由平台各自猜，统一交给核心解析：
```
enum ImportPayloadKind { zephyr, clashInstall, url }
record ImportItem { name: String?, url: String, autoUpdateHours: Int32? }   // url 为完整 http(s) 链接（未脱敏，只在内存里交给拉取）
record ImportPayload { kind: ImportPayloadKind, items: [ImportItem] }       // 1 ≤ items ≤ 20
parseImportPayload(payload: String) throws -> ImportPayload                 // 顶层函数（非 MobileCore 方法），纯解析不联网
```
接受的形态（scheme/host 大小写不敏感，载荷 ≤ 4096 字节）：
1. **桌面同步 v1，单条**：`zephyr://import?url=<pct>&name=<pct>&auto=<小时>`；`v` 省略即 1。桌面"同步到手机"默认出这个。
2. **桌面同步 v1，多条**：`zephyr://import?v=1&d=<base64url 无填充(JSON)>`，JSON = `{"v":1,"subs":[{"name":"…","url":"…","auto":12}]}`；`name`、`auto` 可省。
3. **社区通用**：`clash://install-config?url=…&name=…`，`clashmeta://`、`mihomo://` 同。
4. **裸链接**：`http(s)://…`。

校验：url 走桌面 `validate_subscription_url_basic`，name 走 `validate_subscription_name`，auto ∈ [0, 720]。`v` > 1 → `Invalid("导入码版本 vN 过新，请更新 Zephyr")`；其余不识别 → `Invalid`。
平台流程：`parseImportPayload` → 多条时列出确认 → 每条按 §14 拉取 → `importSubscription(item.name ?? "", item.url, fetched, item.autoUpdateHours ?? 默认, …)`。MockEngine 对 `qr/clipboard` 也应先过同一规则（形态 1–4 之外报错）。
桌面端生成二维码的实现不在本仓库（不改 Zephyr 公开仓库）；格式以本节为准，桌面侧按此出码即可。

### 15.a 校验样本（2026-11-14，只追加）
`contract/fixtures/import-payload-v1.json`：§15 四种形态 + 典型拒绝的输入→期望输出（`ok.kind` ∈ `zephyr|clashInstall|url`，`err` ∈ `invalid|subscription_invalid`）。core-mobile `import_payload::tests::fixtures` 逐条比对；两端 MockEngine / UI 预解析（如扫码即时提示）应以同一份样本做单测，保证 Mock 与真核心行为一致。

### 15.b 指令解析样本（2026-11-14，只追加）
回应 Android REVIEW-Q1 H-P1-9。§9 `commandSuggestions` 仍由引擎决定执行什么；输入框下划线与"服务 / 地区 / 范围 / 操作"卡片由平台本地 token 化（iOS `CommandTokenizer`、Android `CommandParser`），两端以原型 `parse()` 为准。
`contract/fixtures/command-parse-v1.json`（`tools/gen-command-parse-fixtures.mjs` 从 `design/prototype/index.html` 直接抽出 `SVC/RGN/ACT/parse()` 生成，`--check` 校验未漂移）：每条 `input` → `service`（显示名）、`scope`（AI|视频|其他）、`region{name,code}`、`action`（直连|4K）、`tokens[{start,len,kind,text}]`（kind ∈ service|region|action，UTF-16 下标）。两端单测应逐条比对。
平台可在样本之外做更严的改进（如两字母码只认独立单词），但样本内条目结果须一致；`视频|流媒体` 的下划线按实际匹配长度（原型固定 2 字为笔误，样本不收录）。

### 15.c 场景漏斗计数（2026-11-14，core-mobile 已实现，只追加）
回应 Android REVIEW-Q1 H-P1-8 / iOS REVIEW-Q1 H-P2-9（场景 sheet 漏斗与"检测自 N 个订阅中的 M 个节点"不能编造）：
```
record NodeFunnel { sourceCount: UInt32, poolSize: UInt64, tested: UInt64, reachable: UInt64, underThreshold: UInt64, thresholdMs: Int32 }
nodeFunnel(nowMillis, maxAgeMillis, thresholdMs) throws -> NodeFunnel   // maxAge ≤ 0 不限新鲜度；thresholdMs ≤ 0 按 300
```
每个节点只看最近一次样本；`tested` 含超时、只数仍在库中的节点；`reachable` = ms ≥ 0；`underThreshold` = 0 ≤ ms < thresholdMs。
建议文案：lede"检测自 {sourceCount} 个订阅中的 {poolSize} 个节点"；漏斗"全部 {poolSize} → 已测速 {tested} → 可连通 {reachable} → 延迟低于 {thresholdMs} ms {underThreshold}"，新鲜度与场景候选一致用 24 h。
原型里"可访问 GPT / 可访问 GPT、Claude 和 Gemini"需要逐节点按服务探测，核心不做（§14.z 只探测场景出口），平台不显示这两级。Mock：sourceCount / poolSize 取原型 lede（2 / 512），其余按 mock 延迟表现算，不另编数字。

### 15.d 扫描目标与扫描进度（2026-11-14，core-mobile 已实现，只追加）
回应 Android REVIEW-Q1 H-P1-12 / iOS H-P1-5 的 `scan: ScanProgress?`（原型 10“正在检测 138/512”+ 行内进度条）。测速由平台驱动（§14.w / §14.u），所以进度是**平台本地状态**，核心只负责选出"这一轮该测哪些"：
```
scanTargets(query, limit, nowMillis, maxAgeMillis) throws -> [UInt64]   // limit ≤ 512（一批 latencyTestBatch）
struct ScanProgress { done: Int, total: Int }                            // 平台本地，不过 FFI
```
- 顺序：查询结果中从未测过的在前（按结果集顺序），再按上次测速时间从旧到新；maxAge 内已测的不返回；maxAge ≤ 0 时只返回从未测过的。只看结果集前 65536 个节点。
- query 同 queryNodes（场景重测用地区代码，如 "JP"；全库用空串）。
- 平台：`total = 返回个数`；按 64 个一组走 latencyTestBatch → zm_url_test → recordUrlTest（未连接时 tcpPingTargets → recordLatencies），每组回来 `done += 本组个数` 并刷新行内进度；`done == total` 或取消时清空 `scan`。返回空数组 = 无需扫描，不显示进度。
- 文案：“正在检测 {done}/{total}”。Mock：按 mock-v0 节点数给 total，done 定时递增即可。

### 15.e 测速有效期与场景重测查询（2026-11-15，core-mobile 已实现，只追加）
回应 iOS（看板 #1）“`scene_api` FRESH_MS 写死 24 h，不跟 `latencyTtlHours`”与“§15.d 场景重测的 query 怎么定”。
```
setLatencyTtlHours(hours: UInt32)      // 0 = 恢复默认 24；进程内有效，平台启动时与设置变更时调用
latencyTtlHours() -> UInt32
record Scene { …, scanQuery: String }  // 追加字段
```
- 有效期影响：`sceneCandidates`、`applySceneChange` 的组内热备、场景自动选点（auto 场景换最快）、`Scene.available`（“n 个可用”）。节点页 / `fastestNodes` / `nodeFunnel` / `scanTargets` 仍由调用方传 `maxAgeMillis`，平台传同一个设置值即可两边一致。
- `Scene.scanQuery`：当前节点所在地区（与 `available`、`sceneCandidates(region = nil)` 同一查询）；未选节点时为空串（全库）。场景重测：`scanTargets(scene.scanQuery, 512, now, ttl)`。
- Mock：`scanQuery` 取所选节点地区，`latencyTtlHours` 记在内存即可。

### 15.f 其余 UniFFI 导出（2026-11-15，补记已有实现，只追加）
以下导出早已存在但契约未列出；`tools/check-contract-exports.mjs`（CI contract job）此后要求每个 `#[uniffi::export]` 方法都在本文出现。
```
// 节点库（一般无需直接调用：importSubscription / updateSubscription / deleteSubscription 已自动重建）
rebuildNodes(sources: [SubscriptionSource]) throws -> BuildReport
rebuildNodesWithProgress(sources, progress: BuildProgress) throws -> BuildReport   // 回调返回 false 取消，旧库不变
rebuildFromSubscriptions(progress?) throws -> BuildReport                            // 由已保存的全部订阅正文重建（启动修复用）
rebuildMockNodes(scale: Double) throws -> BuildReport                                // 开发/演示：原型生成器建库，1.0 = 13,109,802 个
rebuildMockNodesWithProgress(scale, progress) throws -> BuildReport
// 规则层（§14.t / §14.v 的底层；平台一般只用 syncSubscriptionRules 之外的高层接口）
compileRuleLayer(index: UInt32, name, kind: LayerKind, note, defaultPolicy, text) throws -> RuleLayerInfo
loadRules(finalPolicy: String) throws -> RuleStats                                   // 按文件名序重载 rules/ 全部层
syncSubscriptionRules() throws                                                       // 生效订阅的 rules → 第 2 层"订阅规则"，随后热加载
// 链接探针
coreGreeting() -> String                                                             // zephyr-core 版本，确认链接正常
```

### 15.g UniFFI 生成类型名对照（2026-11-15，补记已有实现，只追加）
核心导出的类型名以生成绑定为准；下表是契约早期名与生成名的对照，平台已按右列使用，接口语义不变。`tools/check-contract-exports.mjs` 同时校验每个 `uniffi::Record / Enum / Object / Error` 与回调接口的类型名都在本文出现。
```
契约早期名                 → 生成类型名
ZephyrError { code, message } → MobileError（枚举：Io / Invalid / Corrupt / NotFound / RuleInputInvalid / SubscriptionInvalid /
                                StaleToken / SubscriptionNotFound / SceneNotFound / NotRunning / Cancelled，平台映射到 §10 ErrorCode）
DnsSettings                → DnsConfig { fakeIp, nameservers, fallback, ipv6 }
TunStack                   → TunStackKind { system, gvisor, mixed }
SceneException             → SceneExceptionView { appId, app, node: NodeRow? }

// 未在前文展开的已有类型
enum BuildPhase { parse, index, write }                       // BuildProgress.onProgress 的 phase；parse 阶段 total = 0 表示未知
record NodeDiff { added: UInt64, removed: UInt64, kept: UInt64 }   // BuildReport 内与旧库的差异
enum GeoKind { geosite, geoip }                               // §14.v compileGeo(kind, nowMillis)
record GroupMember { name, proxyType, latencyMs: Int32? }     // groupMembers；-1 = 超时，null = 未测
record HostActivity { host, scene?, node, connections: Int32, totalBytes: Int64, lastSeenAt: Int64 }   // recentHosts
record HostTrace { host, lastSeenAt, connections, totalBytes, rule, chain: [String], scene?, node }    // hostTrace；chain 自顶层组到出口节点
```

### 15.h 场景节点过滤：视频只用 4K 节点（2026-11-15，core-mobile 已实现，只追加）
原型指令“视频只用 4K 节点”（index.html 1046–1055：“视频仅使用 4K 节点 · 22 个中 14 个支持 4K”）。看板 #1 上 Android / iOS 均同意，本节合并两端意见。
```
enum SceneNodeFilter { uhd }                     // 允许值只此一个；以后加 streaming 等再追加枚举项。null = 不过滤
record NodeRow { …, uhd: Bool }                  // 追加字段
record Scene   { …, nodeFilter: SceneNodeFilter? }   // 追加字段，随现有 scenes() 刷新推送
record NodeFilterPreview {
  matching: UInt32,          // 候选中满足过滤的个数（“14 个支持 4K”）
  total: UInt32,             // 不加过滤时的候选个数（“22 个中”），与 Scene.available 同口径
  poolMatching: UInt64,      // 当前地区节点库中满足过滤的个数（不看测速）；0 = 根本没有 4K 节点
  currentKept: Bool,         // 当前节点满足过滤，或场景尚未选节点
  suggested: NodeRow?,       // currentKept=false 时：满足过滤的最快候选；没有已测候选时为 null
  change: ExitChange?        // = previewSceneChange(sceneId, suggested.id)，出口 IP from → to（toIp 恒 null，同 §14）
}
previewSceneNodeFilter(sceneId: String, filter: SceneNodeFilter, nowMillis: Int64) throws -> NodeFilterPreview   // 新鲜度同 setLatencyTtlHours
setSceneNodeFilter(sceneId: String, filter: SceneNodeFilter?) throws    // 持久化
```
- 4K 判定：节点名含 `4K` / `UHD` / `8K`（不区分大小写，同 subscription.rs 名字推断）；以后订阅有显式标签时优先读标签，名字推断作回退。
  - 共享样本 `contract/fixtures/uhd-names-v1.json`（`{name, uhd}`，core-mobile `uhd_fixtures` 单测逐条比对）：仅 ASCII 不区分大小写，全角 `４Ｋ`、开尔文符号 U+212A（`4K`）、分隔开的 `4 K` 不算（2026-11-16 补第 19 例，iOS #170 提出）。两端 Mock 的名字判定应逐条比对。
- 过滤生效范围：该场景的 `sceneCandidates`、`Scene.available`、`applySceneChange` 组内热备、auto 场景换最快。`nodeFunnel` / `fastestNodes` / `scanTargets` 不带场景，不受影响。
- **不主动切走当前节点**（同 §14.y）：`setSceneNodeFilter` 只改之后的候选与自动选点。当前节点不满足时由平台用 preview 的 `suggested` + `change` 出“更改出口 IP？”确认卡，用户确认后照常 `applySceneChange(sceneId, suggested.id)`。
- `poolMatching == 0` 时 `setSceneNodeFilter(…, uhd)` 抛 `MobileError.Invalid`，场景不变。平台应先 preview：`poolMatching == 0` 禁用该指令并提示“没有支持 4K 的节点”；`matching == 0 && poolMatching > 0` 表示有 4K 节点但还没测速，可提示先重测（`scanTargets(scene.scanQuery, …)`）。
- 传 `null` 清除过滤，总是成功。未知 sceneId 抛 `SceneNotFound`。
- 文案建议：“视频仅使用 4K 节点 · {total} 个中 {matching} 个支持 4K”；currentKept 时补“当前节点保持不变”。
- Mock：`uhd` 按名字判定；preview 按 mock 候选算，`change` 复用 previewSceneChange 的 mock。

## 16. v0.4 追加（2026-11-18，发版审计 #209 契约补定义，只追加）
来源：发版前审计（`docs/audit/`，#206）引擎 E01–E47、UI U1–U35 中归 A 的契约缺口。决策规则：原型定义了的照原型；原型没定义的，取对用户更安全的行为并写明理由。本节优先于 §0–§15 中与之冲突的旧描述（旧描述保留不删）。

### 16.a 网络与路由（E10 / E04 / E11 / E18 / E01 / E03）

**① 局域网绕过（E10，两端共同行为，用户不可关）**
隧道的路由表**必须排除**以下网段，这些地址的流量走系统网络、不进 TUN（规则/全局/直连三种模式都一样）：
```
IPv4：10.0.0.0/8, 127.0.0.0/8, 169.254.0.0/16, 172.16.0.0/12, 192.168.0.0/16, 224.0.0.0/4, 255.255.255.255/32
IPv6：fe80::/10, fc00::/7, ff00::/8（::1 本就不进 TUN）
```
- 理由：全局模式下打印机、投屏、NAS、路由器后台若被代理，要么不可达，要么把局域网请求发给远端节点（隐私问题）。iOS 现状已如此（`TunnelNetworkSettingsFactory`）。
- **不排除** fake-ip 段 198.18.0.0/16（DNS 劫持与 fake-ip 依赖它进 TUN），也不排除 100.64.0.0/10（运营商 NAT 段，可能是公网服务）。
- iOS：`NEIPv4Settings.excludedRoutes` / `NEIPv6Settings.excludedRoutes`（现状保持）。
- Android：API 33+ 用 `VpnService.Builder.excludeRoute(IpPrefix)`；API < 33 用 `addRoute` 加补集路由（0.0.0.0/0 减去上表；v6 同理，仅在 IPv6 开启时）。补集由平台本地算好写成常量表并加单测。
- 核心不额外前插 `IP-CIDR,…,DIRECT` 规则：路由层排除已覆盖三种模式，规则层前插只对规则模式有效，还会改变规则页的匹配结果。

**② 底层网络与计费属性（E04）**
- VPN 的计费属性**必须**跟随底层网络：蜂窝 = 计费，Wi‑Fi 按系统判断。其他 App（和 WorkManager 的 `UNMETERED` 约束、本 App 的「仅在 Wi‑Fi 下…」判断）读到的必须是真实值。
- Android：删除 `setMetered(false)`（保持默认 true，即"任一底层网络计费则 VPN 计费"），并用 `ConnectivityManager.NetworkCallback` 跟踪默认网络，调用 `setUnderlyingNetworks(arrayOf(当前默认网络))`；默认网络消失时传 `null`。
- iOS：NE 由系统沿用底层网络属性，无需处理。
- 平台判断"当前是否计费 / 是否 Wi‑Fi"时看**底层网络**（Android `NetworkCapabilities` of 底层网络，或 VPN 网络的 `NET_CAPABILITY_NOT_METERED`——前提是上面已修好；iOS `NWPathMonitor` 的 `isExpensive` / `isConstrained` / `usesInterfaceType(.wifi)`）。

**③ 网络切换后的统一动作（E04）**
默认底层网络变化（Wi‑Fi ↔ 蜂窝、换了 SSID；不含同一网络上的短暂重连 / iOS `reasserting`）后，平台在隧道运行时：
1. 去抖 2 s 后调用一次 `closeAll`（旧接口上的连接已失效，关掉让 App 立刻重连，而不是挂到超时）；
2. 重新评估受信任 Wi‑Fi（见 ⑤）；
3. 场景故障探测的下一轮立即执行（iOS 仅在前台时，见 §16.f）。
不重载配置、不重建 TUN。

**④ IPv6（E11，平台差异登记）**
`TunSettings.ipv6 = false` 的语义是"IPv6 流量被阻断，不得绕过隧道直连"。两端实现不同、结果相同，均保留：
- iOS：始终把 `::/0` 路由进隧道（防泄露），IPv6 关闭时由 mihomo 丢弃；
- Android：IPv6 关闭时不添加 v6 地址/路由，按 `VpnService.Builder` 文档该地址族被系统阻断。不得调用 `allowFamily(AF_INET6)`。

**⑤ 按需连接 / 受信任的 Wi‑Fi（E01，两端语义）**
字段：`onDemand`、`trustedWifi: [String]`（SSID 列表）、`disconnectOnTrusted`。默认值见 §16.c。
- 生效前提：用户**至少手动连接过一次**（首次连接时才会请求 VPN 授权；在此之前按需连接不做任何事，也不弹授权）。
- **用户手动断开 = 暂停按需连接**，直到用户下次手动连接（含小组件 / 控制中心 / 快捷开关 / 通知的"断开"）。否则用户无法断开（E02）。
- 受信任 Wi‑Fi：`disconnectOnTrusted && 当前 SSID ∈ trustedWifi` 时断开隧道；离开该网络且 `onDemand` 开启、且未处于"手动断开暂停"时自动重连。`trustedWifi` 为空时无任何效果。
- iOS：`NEOnDemandRuleDisconnect(ssidMatch: trustedWifi)`（仅当 disconnectOnTrusted）+ 末尾 `NEOnDemandRuleConnect`；手动断开前先 `isOnDemandEnabled = false` 并保存，手动连接时恢复。读 SSID 不需要定位权限。
- Android（没有系统级按需规则，平台自己实现）：
  - `onDemand` = **自动重连**：用户连接后，若 VPN 服务被系统杀掉 / 进程重启 / 设备重启，且上次状态是"已连接且非手动断开"，则自动重新连接（`START_STICKY` + `RECEIVE_BOOT_COMPLETED` 接收器；若不实现开机重连就删掉该权限）。网络从无到有时同样重连。
  - 受信任 Wi‑Fi：前台服务里用 `NetworkCallback` 监听 Wi‑Fi，读 SSID（Android 10+ 需要 `ACCESS_FINE_LOCATION` 且系统定位开关打开；`NEARBY_WIFI_DEVICES` 不能代替）。**拿不到 SSID 时一律按"不受信任"处理**（保持连接——宁可多保护，不可误断），设置页该行显示"需要定位权限才能识别 Wi‑Fi 名称"并提供授权入口；只在用户打开受信任 Wi‑Fi 页时请求权限，不在启动时请求。
  - 系统"始终开启的 VPN"已启用（API 29+ `VpnService.isAlwaysOn()`）时：受信任 Wi‑Fi **不自动断开**（锁定模式下断开会断网），该行显示"由系统『始终开启的 VPN』管理"。
- 两端都不得在用户未操作时首次弹出 VPN 授权。

**⑥ 常开 / Kill switch（E03，平台差异登记）**
- Android：由系统设置"始终开启的 VPN / 屏蔽未使用 VPN 的连接"提供，App 不自行实现；资料库可提供跳转系统 VPN 设置的入口。
- iOS：v1 **不**开 `includeAllNetworks` / `enforceRoutes`（会让 ① 的局域网排除失效，并影响 AirDrop / CarPlay 等本地功能）。v1 不承诺 Kill switch。

**⑦ `strictRoute`（E18）**
核心运行配置固定 `auto-route: false`（路由由系统 VPN 框架设置），mihomo 的 `strict-route` 只在 auto-route 下生效，因此 `TunSettings.strictRoute` **在移动端无效**。字段保留（只追加不改名，旧数据可解码），默认值不变；平台**不得**在 UI 展示该开关。防泄露由 ① 路由排除 + ④ IPv6 阻断保证。

### 16.b 错误码映射（E07 / E43 / E27）

**① 核心 `MobileError` → §10 `ErrorCode` 权威映射表**。先看"调用处覆盖"，没有覆盖的用默认列。两端各加一个表驱动单测逐行比对本表。

| MobileError | 默认 ErrorCode | 调用处覆盖 |
|---|---|---|
| `Io` | `internal` | 消息含 `os error 28` / `No space left` / `ENOSPC` → `storage_full`（任何调用） |
| `Invalid` | `internal` | `parseImportPayload` / `importSubscription` / `previewSubscriptionUpdate` / `updateSubscription` → `subscription_invalid`；`testRule` / `overrideHost` / `connectionTrace` 的 host 输入 → `rule_input_invalid`；`setSceneNodeFilter(…, uhd)` → `rule_input_invalid`（UI 应先 preview，见 §15.h，正常不会走到） |
| `Corrupt` | `internal` | 启动时 `nodeIndex` / `ruleStats` 遇到 → 平台先自动 `rebuildFromSubscriptions` 一次，仍失败才报 `internal` |
| `NotFound` | `internal` | `node` / `nodeDetail` / `sceneCandidates` 里的节点 → `node_not_found`；`groupMembers` / `selectInGroup` / `testGroup` → `group_not_found`；`hostTrace` / `connectionTrace` → `node_not_found`（§13 已定）；"节点库未建立" → `subscription_not_found`（还没有订阅） |
| `RuleInputInvalid` | `rule_input_invalid` | — |
| `SubscriptionInvalid` | `subscription_invalid` | — |
| `StaleToken` | `stale_token` | 平台按 §5 用原查询重查一次；重查仍失败报 `stale_token`（**不是** `internal`），UI 不提示，回到列表顶部 |
| `SubscriptionNotFound` | `subscription_not_found` | — |
| `SceneNotFound` | `scene_not_found` | —（覆写、例外、场景节点过滤等所有带 sceneId 的调用都一样） |
| `NotRunning` | `not_running` | — |
| `Cancelled` | `cancelled` | UI 不提示 |

- 平台自身的错误：VPN 授权被用户拒绝 → `vpn_permission_denied`（**只有**这一种；iOS `startVPNTunnel` / 保存配置的其他失败 → `internal`，扩展启动失败按扩展写回的 errorCode）；拉取订阅见 §16.i；离线（无可用网络）→ `network_unavailable`。
- `message` 只进日志，UI 一律按 code 本地化（§0.5）；任何把 `message` 原文显示给用户的地方都按缺陷处理（U27）。**v0.10 修订见 §22.b**：折叠的「错误详情」例外。

**② 没有订阅时连接（E07）**
- 引擎 `connect()` 在订阅列表为空时抛 **`subscription_not_found`**（不再用 `subscription_invalid`：用户没有订阅，不是订阅坏了）。
- UI：订阅为空时首页大开关不发起连接，直接打开导入面板；小组件 / 控制中心 / 快捷开关 / 快捷指令触发时收到 `subscription_not_found`，打开 App 到导入面板（无法打开时显示"还没有订阅"）。
- §14.x 扩展找不到 `file-descriptor: -1` 哨兵（有订阅但配置文件缺失/损坏）仍是 `subscription_invalid`。

**③ 重载失败（E27）**
需要重载的操作（`applySceneChange` 返回 needsReload、`setGlobalNode`、`overrideHost`、`setSceneException`、`setSceneSource` 的 auto 换点、订阅更新、设置热应用）按下表处理：

| 隧道状态 | 行为 |
|---|---|
| 未运行 / 已断开 | 只改核心状态，不重载；下次连接时生成的配置自然包含改动。操作成功。 |
| 连接中 | 排队，连上后补一次重载（多次合并为一次）。操作成功。 |
| 已连接，写配置或 `zm_reload` 失败 | **回滚**核心里的改动（场景：`applySceneChange(sceneId, previous)`；覆写：恢复原 `hostOverride`；例外：恢复原节点或 null；全局节点：恢复原节点），然后抛错：写配置失败按 ① 的 `Io` 规则（多为 `storage_full` / `internal`），`zm_reload` 失败 → `core_crashed`。UI 显示"未能应用更改"，不显示"已切换"。 |

理由：不回滚时 UI 显示新节点、实际流量仍走旧配置，用户看到的和实际不一致；不报错（静默吞掉）同样如此。不新增错误码，沿用 `core_crashed`，免得两端 14 种语言再加文案。
### 16.c Settings 全字段默认值、选项与生效方式（U17 / U18 / U19 / E42 / E15 / E16）
首次安装（Release）与 Mock 一致使用下表默认值；**mock-spec 的演示值（如 trustedWifi=["家"]）不得进入 Release 默认值**。原型（index.html 设置 / 订阅页）给出的状态优先。

| 字段 | 默认 | 取值 / 选项 | 改动后生效方式 | 依据 |
|---|---|---|---|---|
| `onDemand` | **true** | — | 立即（§16.a⑤） | 原型设置页开关为开 |
| `trustedWifi` | `[]` | SSID，1–32 字节 UTF‑8，去重，≤ 50 项 | 立即 | 原型"家"为演示数据 |
| `disconnectOnTrusted` | **true** | — | 立即 | 原型该行说明"连接后自动断开"即该列表的含义；列表为空时无效果 |
| `localProxyEnabled` | false | — | 隧道运行中热重载 | §14.z |
| `localProxyPort` | 7890 | 1024–65535，越界拒绝保存 | 热重载 | 原型 127.0.0.1:7890 |
| `localProxyAuth` | true | — | 热重载 | 原型"需要密码" |
| `testOnWifiOnly` | true | — | 立即；范围见下 | 原型开 |
| `latencyTtlHours` | 24 | **6 / 12 / 24 / 72** | 立即 `setLatencyTtlHours` | 原型 24 h；选项取两端并集 |
| `autoUpdateHours` | 12 | **6 / 12 / 24 / 48** | 立即；见下 | 原型"每 12 小时" |
| `updateOnWifiOnly` | true | — | 立即 | 原型开 |
| `showChangesBeforeUpdate` | **false** | — | 立即 | 原型订阅页开关为关 |
| `dns` | §13 | — | 热重载 | §13 |
| `tun.stack` | gvisor | system / gvisor / mixed（v1 不展示） | **需重连** | §13 |
| `tun.mtu` | 9000 | 1280–9000，越界拒绝保存 | **需重连** | 核心与 iOS 隧道均 clamp ≥ 1280 |
| `tun.ipv6` | false | — | **需重连** | §13、§16.a④ |
| `tun.strictRoute` | true | 移动端无效，不展示 | — | §16.a⑦ |
| `accent` | blue | blue / green / orange / pink | 立即 | 原型 |
| `appearance` | system | system / dark / light | 立即 | 原型"跟随系统" |
| `shareDiagnostics`（**新增**） | false | — | 立即 | 原型隐私区"共享诊断数据"为关 |
| `shareAnonymousPattern` | false | **废弃**，不展示 | — | 见 U19 |

- **testOnWifiOnly 的范围**：计费网络（§16.a② 的底层网络判断）下跳过**自动**测速——节点页停止滚动后的可见行测速、`scanTargets` 扫描、陈旧场景自动重测、周期性服务/出口探测。**不跳过**：用户主动点的"重新检测 / 测速"（用户意图明确），以及场景故障探测（§14 failover，每场景每 60 s 一个 generate_204，流量可忽略；跳过会让视频/其他场景在蜂窝网络下坏了也不自动换）。iOS 现状在计费网络下跳过故障探测，需改。
- **updateOnWifiOnly 的范围**：只管后台自动更新（含规则集 / GEO 刷新）；用户手动更新、导入不受限制。
- **showChangesBeforeUpdate 的范围**：只管用户手动更新（左滑更新、更新全部），开启时先 `previewSubscriptionUpdate` 出差异再确认；自动更新从不弹确认。
- **autoUpdateHours**：既是导入时的默认间隔（`item.autoUpdateHours ?? settings.autoUpdateHours`，E32），也是"全部订阅的更新间隔"：用户改这个设置时，平台对每个 `autoUpdateHours > 0` 的订阅调用 `setSubscriptionAutoUpdate(id, hours)`（§16.g）；`= 0`（导入码指定的"手动更新"）的订阅保持手动，不被覆盖。
- **"需重连"字段**：改动后若隧道已连接，设置页在该组下方显示"重新连接后生效"，不自动断开重连。"热重载"字段：隧道运行中重写配置并 reload（失败按 §16.b③）。
- **U19 隐私开关统一为一个字段 `shareDiagnostics`**（原型文案"共享诊断数据"）。v1 没有任何遥测或上传，该开关只影响日志页"分享"导出的内容：开 = 日志前附一段诊断摘要（App 版本、系统版本、本节设置里除 `trustedWifi` 之外的值、最近 20 个错误码与时间），关 = 只导出日志原文。两端都不得在别处读取它。`shareAnonymousPattern` 废弃：今日卡片分享始终附带图案（图案由用量生成，不含节点名与 IP，§8 注释），字段保留只为旧数据可解码。
- **Android 专有 `excludedApps`**（E14）：契约外扩展，登记于此；默认 `[]`；v1 不提供 UI，Android 保持空列表即可（不得出现有字段无入口又生效的状态）。
- **解码与迁移（E42）**：设置按字段宽松解码——缺字段、未知字段、单个字段值非法时只把**该字段**回落为本表默认值，**绝不**因一个字段失败把整份设置重置。两端各加"v0.3 时代的旧设置 JSON 能解码且其余字段保持"的单测。
- **写入失败**：先乐观更新 UI，写入失败回滚并提示（iOS 顶部横幅、Android 吐司），不得静默吞掉。
- **日志页级别**不属于 Settings：分段默认 info，不持久化，与 mihomo 日志级别的联动见 §16.h。

### 16.d 指令语义（U4 / U24 / U25 / E41，以原型 `render()` / `apply()` 为准）
输入框 token 化仍按 §15.b 共享样本。解析出 `{svc, rg, act}` 后按下表出**预览卡**，用户点"应用"才执行，执行后出 5 s 撤销吐司（§16.e）。原型 index.html 1020–1061。

| 输入（例） | 条件 | 预览卡 | 执行 | 撤销 |
|---|---|---|---|---|
| "Gemini 走日本" | 服务 token（AI / 视频范围的单个服务）+ 地区，无操作 | "Gemini 使用日本节点"；"N 个可用，将使用 东京 03"；地区与当前出口不同则显示出口 IP 行；该服务原有例外时加"Claude 将不再使用固定出口 US-Fixed-01"；末行"日本节点均不可用时，Gemini 将暂停。" | **只钉该服务的例外**：`setSceneException(场景, appId, sceneCandidates(场景, 地区)[0].id)`；场景的 `selected` 与其他服务不变 | 恢复该 appId 原例外节点（原来没有则传 null） |
| "视频走日本" | 场景 token（视频 / 流媒体）+ 地区 | "视频 使用日本节点"…；末行"日本节点均不可用时，将使用场景中的其他节点。" | 整个场景 `applySceneChange(场景, 候选[0])` | `applySceneChange(场景, previous)` |
| "GitHub 直连" | 服务 token + 操作"直连"，且该服务属"其他"范围 | "GitHub 直连"；"GitHub 的流量将不经过代理。"；出口 IP 行"→ 本机网络"；"仅在 Zephyr 中生效，订阅配置保持原样。" | **只让该域名直连**：`overrideHost(host, direct, nil, persistent: true)`，host：GitHub = `github.com`、Telegram = `telegram.org` | `overrideHost(host, unchanged, nil, true)` |
| "视频只用 4K 节点" | 操作"4K" | §15.h | §15.h | §15.h |
| "香港" | 只有地区 | 节点结果：该地区按缓存延迟最快的前 5 个 + "查看全部"（打开节点页，查询 = 地区代码） | 点行打开节点详情 | — |
| `github.com` / IP | 像域名或 IP | 测试规则（`testRule`），点开连接轨迹 | — | — |

- 服务 + 地区但候选为空：预览卡显示"<场景>中没有<地区>节点"，按钮禁用"无可用节点"。
- **AI / 视频范围的服务 + "直连"**（如"Gemini 直连"）v1 **不出预览卡**（只显示解析卡片）：一个应用对应多个域名，单域名覆写会让用户以为整个应用直连了，实际没有；等核心按应用目录提供域名清单后再开放。这是对原型的有意收窄。
- "其他"范围的服务 + 地区（如"GitHub 走日本"）：原型不出预览卡，照原型。
- 例外是单节点钉住：例外节点不可用时该服务暂停，任何自动逻辑都不改（§14.y）。原型对视频服务写的"将使用场景中的其他节点"只适用于整场景（第 2 行），视频**服务**例外的末行也用"将暂停"文案，不得承诺做不到的回退。
- 吐司：例外"<服务> 现使用<节点>"；整场景"<场景> 现使用<节点>"；直连"<服务> 现为直连"；4K"视频现仅使用 4K 节点"。iOS 现有"%@ 现使用%@"在整场景切换时用于服务名的写法按此改正。
- **空输入的"建议"（U24）**：原型 `SUG` 的 4 条示例短语（"Gemini 走日本"、"GitHub 直连"、"视频只用 4K 节点"、"香港"，按界面语言本地化，Android 现有 `command_examples`），点按**只填入输入框**并重新解析，不直接执行。
- **§9 `commandSuggestions` 的地位（E41）**：指令的解析与计划属于平台 UI 层（本节），§9 引擎接口降为可选——Mock 可继续实现，真实引擎可返回 `[]`。平台可在本节之外加增强（如单独输入"全局 / 规则 / 直连"切换模式、"连接"），但必须先出可见的结果行、用户点按才执行，且不得改变 §15.b 样本内输入的解析结果。
- **多语言别名（U25）**：除原型中英别名外，平台可加其他语言别名，前提是不改变样本结果；**两端共用同一张表**，以本表为准（新增先改本表）。目前登记（来自 Android `CommandParser`）：

| 类 | 键 | 追加别名 |
|---|---|---|
| 地区 | JP | اليابان، طوكيو، ژاپن، توکیو، جاپان، ٹوکیو |
| 地区 | US | الولايات المتحدة، أمريكا، آمریکا، امریکا، امریکہ |
| 地区 | HK | هونغ كونغ، هنگ کنگ، ہانگ کانگ |
| 地区 | SG | سنغافورة، سنگاپور |
| 地区 | TW | تايوان، تایوان، تائیوان |
| 地区 | GB | المملكة المتحدة، بريطانيا، بریتانیا، انگلیس، برطانیہ |
| 地区（原型外） | KR | 韩国、首尔、kr、كوريا، کره، کوریا |
| 地区（原型外） | DE | 德国、法兰克福、de、ألمانيا، آلمان، جرمنی |
| 操作 | 直连 | مباشر، مستقیم، براہ راست |
| 场景 | 视频 | الفيديو، فيديو، ویدیو، ویڈیو |

  ja / ko / ru / es / tr / vi / sw / tk / my 暂无别名，v1 不要求；两字母代码只认独立单词（§15.b 已允许）。

### 16.e 格式、提示与外链（U13 / U16 / U20 / U21 / U23 / U26 / U28 / U29）

**① 字节与速率（U21）**——十进制单位（1 KB = 1000 B，与原型、系统存储显示一致），数字用西文 0–9，**四舍五入（half-up），不截断**：
- 字节：`< 1 KB` 整数 B；KB 整数；MB `< 100` 一位小数、`≥ 100` 整数；GB、TB **始终一位小数**（含 ≥ 100 GB，"186.4 GB"）。
- 速率：B/s、KB/s 整数；MB/s、GB/s 一位小数。
- 进位：舍入后达到 1000 的升一级（999.6 KB → "1.0 MB"，999.96 KB/s → "1.0 MB/s"）。
- 样例：0 → "0 B"；999 → "999 B"；1499 → "1 KB"；1500 → "2 KB"；12_345_678 → "12.3 MB"；186_449_999_999 → "186.4 GB"；194_600 B/s → "195 KB/s"；2_849_999 B/s → "2.8 MB/s"。

**② 时长（U20）**：`H:MM:SS`，不足 1 小时也带小时位（"0:04:07"），与原型 `renderDur()` 一致。

**③ 到期文案（U16）**：按设备时区的**日历日**差算（不是 24 小时整除）。已过 → "已到期"；当天 → "今天到期"；1–6 天 → 订阅页"11月9日到期"（月日）、首页"周一到期"（星期）；≥ 7 天 → "26 天后到期"。

**④ 到期 / 用量警告（U13）**：订阅满足任一条件即琥珀色警告（用量条与到期文案，订阅页与首页一致）：
- 已到期或 **≤ 7 个日历日**内到期；
- `usedBytes / totalBytes ≥ 80%`（即剩余 ≤ 20%），totalBytes 缺失或为 0 时不判断。
原型：Orbit 3 天后到期、用量 88% → 警告；Nebula 26 天、57% → 不警告。

**⑤ 到期通知（U29，原型第 17 章"Orbit 将于 11月9日 到期 · 剩余 12.0 GB"）**：
- 每个订阅、每个 `expiresAt` 值只通知一次：在到期日前 3 个日历日的 10:00（本地时间）；若首次得知时已在 3 天内且未到期，则在下一次后台检查 / 回前台时立即通知。已到期不通知。`expiresAt` 变化（续费）后重新计算。
- 正文：标题"<订阅名> 将于 <月日> 到期"，副文"剩余 <剩余流量>"（无流量信息则省略）。点按打开订阅页。
- 权限：Android 13+ 复用前台服务通知已申请的 `POST_NOTIFICATIONS`，被拒则不发；单独的通知渠道"订阅提醒"。iOS 用 **provisional** 授权（不弹窗，静默送达通知中心），在首个带 `expiresAt` 的订阅导入后申请；iOS 用 `UNCalendarNotificationTrigger` 预排，订阅变化时重排。

**⑥ 撤销窗口（U23）**：默认 5000 ms（token `motion.undo-window`）。读屏开启时延长：Android 用 `AccessibilityManager.getRecommendedTimeoutMillis(5000, FLAG_CONTENT_TEXT | FLAG_CONTENT_CONTROLS)`；iOS 在 VoiceOver / 切换控制开启时用 **15 s**，并在吐司获得无障碍焦点期间不自动消失。两端吐司出现时朗读其文案和"撤销"操作。

**⑦ 外链 scheme（U26）**：两端都注册 `zephyr://`、`clash://`、`clashmeta://`、`mihomo://`（§15 形态 1–3）。打开外链一律先 `parseImportPayload`，再出确认面板列出来源与每一条（名称 / 脱敏 URL），用户确认才拉取导入，从不自动导入；`http://`（非 TLS）条目在面板上标注不安全。解析失败按 §16.b① 显示 `subscription_invalid`。

**⑧ 最近连接（U28）**：= mihomo 当前**活跃**连接（`activeConnections` 最新 ≤ 200 条）按 host 聚合，即 `MihomoClient.recentHosts(50)`，按 `lastSeenAt` 倒序，最多 **50** 个域名（§13 上限）；没有活跃连接时显示空态。原型示例为 5 条只是演示数据，不是上限。

### 16.f 平台差异登记（E19 / E20 / E21 / E25 / E28 / E33 / E12，保留，不作为缺陷）

| 项 | iOS | Android | 原因 / 约束 |
|---|---|---|---|
| Go 内存上限（E19） | 30 MB | 48 MB | NE 进程约 50 MB 硬上限 |
| 已连接测速 `zm_url_test` 并发（E20） | 8 | 32 | 同上；契约上限 32；超时 5000 ms、URL `https://www.gstatic.com/generate_204` 两端相同 |
| 场景故障探测（E21） | 仅 App 前台且已连接时，60 s 一轮 | 前台服务内常驻，60 s 一轮 | iOS App 后台被挂起、扩展不链接核心；iOS 后台出口坏了不会自动切换 |
| 服务健康 / 出口周期探测（E25） | 仅 `retestScene` 时 | `retestScene` + 已连接时最多每 10 分钟一轮 | 允许；周期探测遵守 testOnWifiOnly（§16.c）；UI 以 `checkedAt` / `testedAt` 显示新鲜度，不假装实时 |
| 陈旧场景自动重测（E28） | `SceneRetestPlanner`：前台 / BG 刷新时 | `SceneRetestPlanner`（#226）：前台服务内 | **规则两端相同**：已连接、`testedAt` 为空或超过 `latencyTtlHours`、同一场景两次自动尝试间隔 ≥ 30 分钟、遵守 testOnWifiOnly；只是触发时机随平台后台模型不同 |
| 订阅更新后重载（E33） | 每次更新都重载 | 仅生效订阅更新时 | **统一为**：隧道运行中，任何订阅更新成功（正文有变化）后重写配置并重载一次（`updateAll` 合并为一次）——场景引用的节点可能来自非生效订阅；Android 手动更新路径须补 |
| 回环 mixed 端口（E12） | 仅 `localProxyEnabled` 时开，尊重 `localProxyAuth` | 始终开：未启用本地代理时用 20000–60000 的随机私有端口且总是鉴权，供服务 / 出口探测（App 自身被排除在 VPN 外） | 允许；用户启用本地代理后 Android 也必须尊重 `localProxyPort` 与 `localProxyAuth` |
| `ConnectionInfo.app` | 恒 null | 有 | §13 已定 |

后台能力矩阵（供审阅时对照，不再作为缺陷反复提出）：

| 能力 | iOS（App 挂起，只有扩展在跑） | Android（前台服务常驻） |
|---|---|---|
| 流量 / 今日用量记账 | 扩展记账 | 服务记账 |
| 场景自动切换 | 后台不跑 | 每 60 s |
| 订阅自动更新 | BGAppRefresh（系统决定，最早 4 h）+ 回前台检查 | WorkManager 每小时检查（按 §16.c 约束网络） |
| 小组件刷新 | App 写入 + 15 分钟 timeline + 零点条目 | 连接期间每 60 s，**须加零点刷新**（E44） |
| 实时活动 / 常驻通知 | 实时活动 120 s 后标记过期 | 常驻通知持续更新 |

### 16.g 核心与引擎接口追加（U9 / E31 / E32，core-mobile 已实现，只追加）

**① 本地代理凭据读接口（U9）**——平台引擎接口（不过 FFI；凭据存平台安全存储，核心不落盘）：
```
localProxyCredential() async -> String            // "zephyr:<24 位>"；不存在则生成并保存后返回；两端同一格式
resetLocalProxyCredential() async -> String       // 换一个新密码（用户怀疑泄露时）；隧道运行中且本地代理开启 + 需要密码时随后热重载
```
- 格式：用户名固定 `zephyr`，密码 24 位，字母表 `abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789`（去掉易混的 0 O 1 l I），`SecureRandom` / `SystemRandomNumberGenerator`。
- 存储：iOS 钥匙串（`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`，不进 iCloud 备份）；Android 应改为 Keystore 加密（`EncryptedFile` 或 Keystore 包装的 AES），旧明文文件读出后迁移并删除（E42 加固）。
- 本地代理页（资料库 → 本地代理端口）展示：开关、端口、"需要密码"开关；需要密码时显示用户名 `zephyr`、密码（默认遮挡，点按显示）、"复制"（复制 `http://zephyr:<密码>@127.0.0.1:<端口>`；另给 SOCKS5 同格式）、"重新生成密码"。复制时标记为敏感：iOS `UIPasteboard` 设 `expirationDate` 60 s + `localOnly`，Android 13+ 带 `ClipDescription.EXTRA_IS_SENSITIVE`。
- Mock：固定返回 `zephyr:mockmockmockmockmockmock`（24 位），reset 返回同格式新值。

**② 订阅自动更新间隔**（E32 / §16.c）
```
setSubscriptionAutoUpdate(id: String, hours: Int32) throws -> Subscription   // 0 = 手动；0–720，越界 Invalid；未知 id SubscriptionNotFound；落盘
```

**③ `dueSubscriptions` 排除本地订阅（E31）**：没有 url 的订阅（剪贴板正文、文件导入）无从拉取，**永不到期**（此前会每轮到期、每次拉取失败）。`autoUpdateHours == 0` 照旧不到期。

### 16.h 日志级别（E46，core-mobile / mihomo-mobile 已实现，只追加）
```
MihomoClient.setLogLevel(level: String) throws     // PATCH /configs {"log-level"}，热生效不重载；debug|info|warning|error|silent，不区分大小写，其他 → Invalid
RuntimeOptions.logLevel                             // 同上取值；未知值核心按 info 写入（不再让 mihomo 整份配置加载失败）
```
- **默认 `info`**（两端此前写死 `warning`，改为 `"info"`）：与日志页默认分段 info 一致。
- mihomo 会把所有级别的事件推给订阅者，`log-level` 本来只影响它自己的 stdout；mihomo-mobile 的日志环形缓冲（`zm_logs`，500 条）现在**按当前 `log-level` 过滤**，所以默认 info 时 debug 行不会挤掉有用日志。
- 日志页：分段选 **debug** 时平台调用 `setLogLevel("debug")`，离开日志页（或切回其他分段）时 `setLogLevel("info")`；选 warning / error 只是显示过滤，不改 mihomo 级别（这样切回 info 时历史还在）。隧道未运行时无需调用（下次连接按 `RuntimeOptions.logLevel = "info"`）。iOS 经 App Group 的 `MihomoClient(socketPath)` 直接调用，不必走 provider message。
- 日志页级别不持久化（§16.c 末条），重进日志页回到 info。

### 16.i 订阅拉取规范（E35，SSRF 判定 core-mobile 已实现，只追加）
§14 说"平台拉取、核心解析，SSRF/DNS 校验在平台层"，此前两端超时、大小、重定向、UA 各不相同且都没做 SSRF 校验。统一如下（导入、手动更新、自动更新、规则集 / GEO 下载共用；规则集 / GEO 的 URL 来自订阅，同样过 SSRF 校验）。

```
record FetchTarget { host: String, port: UInt16, https: Bool, userEnteredPrivate: Bool }
fetchTarget(url: String) throws -> FetchTarget      // 顶层函数；联网前校验，复用桌面 validate_subscription_url_basic；不合法 → SubscriptionInvalid
isPublicFetchAddress(ip: String) -> Bool            // 顶层函数；DNS 结果可否直连（私网、回环、链路本地、CGNAT、保留段、fake-ip 段、IPv4 映射/内嵌的私网都算否）
```

**① 联网前**：先 `fetchTarget(url)`（不合法直接 `subscription_invalid`，不发任何请求）。导入时的 URL 先过 `parseImportPayload`（§15），再过 `fetchTarget`。

**② 请求参数**（两端相同）：
| 项 | 值 |
|---|---|
| 方法 | `GET`，不带 Cookie（临时会话，不存 Cookie / 缓存 / 凭据） |
| User-Agent | `Zephyr/<App 版本> (<iOS\|Android> <系统版本>) clash.meta mihomo/<内置 mihomo 版本>`——含 `clash.meta` / `mihomo` 让机场返回 mihomo 格式 YAML |
| 其他头 | `Accept: */*`；`Accept-Encoding: gzip`（自动解压，大小按解压后计） |
| 超时 | 建连 15 s；整个请求（含重定向与读完正文）30 s |
| 正文上限 | **32 MB**（解压后），超出中止 → `subscription_fetch_failed`；与 Android 文件导入上限一致（桌面为 10 MB，移动端聚合订阅常见更大的正文） |
| 重定向 | 最多 **5** 跳，平台手动跟随，每跳都按 ③ 校验；`https → http` 降级拒绝 |
| 状态码 | 只接受 2xx；其余 → `subscription_fetch_failed` |
| 正文 | 必须是 UTF‑8（可带 BOM）；交给核心后解析失败 → `subscription_invalid` |
| 头 | `subscription-userinfo`（大小写不敏感）原样放进 `FetchedSubscription.userinfo` |
| 名称 | 导入时无名称：`Content-Disposition` 的 filename（去扩展名、≤ 64 字节）→ 否则 URL host |

**③ SSRF / DNS 校验**（与桌面同语义）：
- `userEnteredPrivate == true`（用户亲手输入的 `192.168.1.2`、`nas.local`、单标签名等）：**允许**——这是用户明确要访问的内网订阅服务；不做公网校验；重定向**只能**回到同一 host。
- 否则：平台解析 host，**每个**解析结果都要 `isPublicFetchAddress == true` 才发请求；任一不通过 → `subscription_fetch_failed`（日志写明 SSRF，UI 不区分）。重定向目标若是私网字面量或解析为私网 → 拒绝。
- **fake-ip 例外**：隧道已连接时，iOS App 的解析结果可能落在 fake-ip 段 `198.18.0.0/16`（请求会经隧道由 mihomo 按规则处理）。此时该段地址视为通过，不再判私网；其他私网结果照旧拒绝。
- 检查与连接之间的 DNS 重绑定无法完全避免（系统 HTTP 栈自行解析）；这是已知残余风险，与桌面 DNS pin 方案相比较弱，记录在此。

**④ 走不走隧道**：
- iOS：App 的请求随系统路由，隧道连着时按规则经隧道，不连时直连。
- Android：App 自身被排除在 VPN 之外（§16.f），为与 iOS 一致，**隧道已连接时经回环 mixed 端口（带凭据）拉取**，未连接时直连。这样被墙的订阅域名在两端都能在连上后更新。
- 两端都不读系统 HTTP 代理设置。

**⑤ 错误码**（补 §16.b①）：离线 → `network_unavailable`；DNS 失败、超时、TLS 失败、非 2xx、超大小、重定向过多 / 降级 / SSRF 拒绝 → `subscription_fetch_failed`；URL 不合法、正文不是订阅 → `subscription_invalid`。

## 17. v0.5 追加（2026-11-21，鸿蒙 HarmonyOS 列，#241，只追加）
鸿蒙端由角色 D 负责（`apps/harmony/`，见 COORDINATION.md §2）。本节给 §11、§16 中按平台分列的条目补上鸿蒙一列；§16 里两端（iOS / Android）共同的行为，鸿蒙**一律照做**，本节不再重复。标"**鸿蒙：待 D 在 M1–M5 确认**"的是目前还没有真机 / 云调试结论的项：D 确认后在本节下追加结论（只追加），确认前按本节写的保守行为实现。依据：D 在 #241 的状态帖与草稿 PR #245（M0 工具链）/ #246（应用骨架 + Mock 引擎）/ #247（core-ohos napi 薄层）。

### 17.a 平台层（补 §11）
- 鸿蒙：`VpnExtensionAbility`（`ZephyrVpnExtAbility`，type=vpn）里 `VpnConnection.create(VpnConfig)` 得到 tun fd，经 runtimeConfig 的 `file-descriptor` 交给 mihomo（`libzmihomo.so`，以库 dlopen，禁止起子进程）；fd 归系统 VPN 框架，核心与桥都不 close，由 `VpnConnection.destroy()` 回收。
- 核心绑定走 core-ohos（napi，§14.w 中"鸿蒙 core 绑定"一条），不走 UniFFI；mihomo 出站防回环用 `zm_set_socket_hook`（§14.w 中"出站防回环"一条），dlopen 前 `setenv DISABLE_LOOPBACK_DETECTOR=1`。
- App 与扩展分进程，经 `filesDir/vpn/` 下的意图文件 / 状态文件通信（原子写 + generation，见 #246 `StartIntent.ets`）。generation 必须单调递增，扩展只执行最新一代意图、丢弃更旧的（否则手动断开可能被一条更早的自动重连意图覆盖）。本 App 的 bundle 放进 `VpnConfig.blockedApplications`（App 自身不进 VPN，与 Android `addDisallowedApplication` 同义）。
- 服务卡片（桌面卡片）：显示只读 `ConnectionState`、`TrafficSample`、当前场景摘要，与 §11 小组件同规则；卡片上的连接 / 断开按钮是例外，经 Ability 执行，卡片上的断开算用户手动断开（暂停按需连接，§16.a⑤）。

### 17.b 网络与路由（补 §16.a）
**② 计费属性（鸿蒙列）**
- 语义与 §16.a② 相同：VPN 网络的计费属性必须跟随底层网络，平台判断"是否计费 / 是否 Wi‑Fi"看**底层网络**（`@ohos.net.connection` 的默认网络 `NetCapabilities`：`bearerTypes` 含 `BEARER_WIFI` / `BEARER_CELLULAR`，计费看 `NET_CAPABILITY_NOT_METERED`）。
- 鸿蒙 VPN 框架是否自动沿用底层网络的计费属性、有无类似 `setUnderlyingNetworks` 的接口：**鸿蒙：待 D 在 M1–M5 确认**。确认前：本 App 自己的"仅在 Wi‑Fi 下…"判断（§16.c `testOnWifiOnly` / `updateOnWifiOnly`）一律读底层网络，读不到时按**计费**处理（宁可少测速、少后台更新）。若确认鸿蒙既不继承、也不能设置 VPN 的计费属性（其他应用会把 VPN 当成不计费），D 在 #241 报告，A 在本节登记为平台差异并评估是否影响发版。

**③ 网络切换（鸿蒙列）**：照 §16.a③（去抖 2 s → `closeAll` → 重评受信任 Wi‑Fi → 故障探测立即一轮），监听用 `connection.createNetConnection().on('netAvailable' / 'netLost' / 'netCapabilitiesChange')`。故障探测在哪个进程跑见 17.c。

**④ IPv6（鸿蒙列）**
- 目标语义不变：`TunSettings.ipv6 = false` = IPv6 被阻断、不得绕过隧道直连。
- 鸿蒙在 VPN 没有 v6 地址 / 路由时是否阻断该地址族（Android `VpnService.Builder` 有此保证）：**鸿蒙：待 D 在 M1–M5 确认**。
- **确认前按 iOS 做法（fail-closed）**：始终给 VPN 配 v6 地址（`fdfe:dcba:9876::1/126`）并把 `::/0`（减去 §16.a① 的 v6 局域网段）路由进隧道，IPv6 关闭时由 mihomo 丢弃。#246 `LanBypass.ets` 现在是 Android 做法（IPv6 关闭时不加 v6 地址 / 路由），需改；只有真机确认鸿蒙会阻断无路由的 v6 后，才可改回 Android 做法并在此追加结论。泄露不允许。

**⑤ 按需连接 / 受信任 Wi‑Fi（鸿蒙列）**
- 鸿蒙没有 iOS 那样的系统级按需规则，平台自己实现，语义照 §16.a⑤ 与 Android 列：`onDemand` = 用户至少手动连接过一次之后的**自动重连**（扩展被系统停掉 / 进程重启 / 网络从无到有时，若上次状态是"已连接且非手动断开"则重连）；用户手动断开（含服务卡片、通知）= 暂停按需连接直到下次手动连接；不得在用户未操作时首次弹出 VPN 授权。
- 开机后自动重连能否实现（开机广播 / 后台拉起 `VpnExtensionAbility` 的限制）：**鸿蒙：待 D 在 M1–M5 确认**；做不到就不做，不申请对应权限，设置页不承诺"开机自动连接"。
- 受信任 Wi‑Fi：用 `@ohos.wifiManager` 读当前连接的 SSID。所需权限（`ohos.permission.GET_WIFI_INFO`，以及是否还需要位置权限 / 位置开关）：**鸿蒙：待 D 在 M1–M5 确认**。规则与 Android 相同：**拿不到 SSID 一律按"不受信任"处理**（保持连接），设置页该行说明原因并给授权入口；只在用户打开受信任 Wi‑Fi 页时请求权限，不在启动时请求。
- 鸿蒙有无"始终开启的 VPN / 锁定模式"系统设置：**鸿蒙：待 D 在 M1–M5 确认**；若有且已开启，照 Android：受信任 Wi‑Fi 不自动断开。

**⑥ 常开 / Kill switch（鸿蒙列）**：v1 不承诺，App 不自行实现（同 §16.a⑥）。

### 17.c 平台差异登记（补 §16.f 鸿蒙列，保留，不作为缺陷）

| 项 | 鸿蒙 | 说明 |
|---|---|---|
| Go 内存上限（E19） | 暂按 Android 48 MB | VPN 扩展进程的内存上限：**鸿蒙：待 D 在 M1–M5 确认**；若扩展有更严的硬上限，按 iOS 的方式下调并在此追加 |
| `zm_url_test` 并发（E20） | 暂按 Android 32 | 契约上限 32；超时 5000 ms、URL `https://www.gstatic.com/generate_204` 与两端相同；扩展内存紧时下调：**鸿蒙：待 D 在 M1–M5 确认** |
| 场景故障探测（E21） | 核心在 App（UI）进程，App 前台且已连接时 60 s 一轮 | App 退到后台后 UI 进程会被冻结；扩展进程能否常驻跑探测：**鸿蒙：待 D 在 M1–M5 确认**。确认前按 iOS 列处理（后台不自动切换） |
| 服务健康 / 出口周期探测（E25） | 至少 `retestScene` 时 | 周期探测与否同上；遵守 testOnWifiOnly |
| 陈旧场景自动重测（E28） | 规则与两端相同；App 前台时触发 | 后台能否触发取决于下表"场景自动切换"一行（扩展常驻或后台任务）：**鸿蒙：待 D 在 M1–M5 确认**；确认前同 iOS，回前台时补测 |
| 订阅更新后重载（E33） | 照 §16.f 统一规则 | 任何订阅更新成功后重写配置并重载一次 |
| 回环 mixed 端口（E12） | 同 Android：App 自身在 `blockedApplications` 里，探测与 §16.i④ 拉取需要回环 mixed 端口 | 具体做法（常开随机端口 + 鉴权，或仅连接时开）：**鸿蒙：待 D 在 M1–M5 确认**；用户启用本地代理后必须尊重 `localProxyPort` / `localProxyAuth` |
| `ConnectionInfo.app` | 暂恒 null | 能否从连接反查应用：**鸿蒙：待 D 在 M1–M5 确认** |
| **控制中心磁贴 / 快捷开关** | **无** | 鸿蒙没有给三方应用的控制中心磁贴 / 快捷开关 API。资料库里"小组件与控制中心（Android 为快速设置磁贴）"一行在鸿蒙只保留服务卡片说明；§16.b②、§16.a⑤ 里提到控制中心 / 快捷开关的条目在鸿蒙不适用 |
| **实时活动 / 实况窗** | **不做** | iOS 实时活动对应的鸿蒙实况窗 v1 不做；连接中的持续状态由 VPN 扩展的常驻通知（若系统提供）与服务卡片承担 |
| **换 App 图标** | **无** | 鸿蒙不提供运行时切换应用图标；强调色只作用于 App 内 |

以上三项（磁贴、实况窗、换图标）是平台差异，**不是缺陷**，审阅时不再作为缺口提出。

后台能力矩阵（鸿蒙列）：

| 能力 | 鸿蒙 |
|---|---|
| 流量 / 今日用量记账 | 扩展进程记账（mihomo 在扩展里）；UI 进程回前台时读 |
| 场景自动切换 | 见上表 E21（确认前：后台不跑） |
| 陈旧场景自动重测 | 同上表 E28（确认前：回前台补测） |
| 订阅自动更新 | 回前台检查 + 后台延迟任务（`workScheduler`，系统决定时机，按 §16.c 约束网络）：**鸿蒙：待 D 在 M1–M5 确认**可用的最短间隔 |
| 服务卡片刷新 | 连接状态变化时主动更新；连接期间每 60 s 主动 `formProvider.updateForm`（同 Android 小组件，不依赖系统定时），由连接期间常驻的 VPN 扩展进程（`VpnExtensionAbility`，流量记账也在这里）发起，不能依赖 UI 进程（退到后台会被冻结）；**须有零点刷新**（同 E44，`scheduledUpdateTime 00:00`）。60 s 为 2026-11-22 定值（#241），M1–M5 真机轮次若发现系统限流再改 |
| 实况窗 / 常驻通知 | 实况窗不做；常驻通知：**鸿蒙：待 D 在 M1–M5 确认** |

### 17.d 订阅拉取走不走隧道（补 §16.i④ 鸿蒙列）
- 鸿蒙 App 自身在 `blockedApplications` 里、不进 VPN（17.a），与 Android 同构，因此照 **Android 列**：隧道已连接时经回环 mixed 端口拉取，未连接时直连；不读系统 HTTP 代理设置。是否带凭据跟随该端口当时的实际配置（端口要鉴权就带 §16.g 凭据，用户开了本地代理且关了"需要密码"就不带）。App 自身其他出站请求（服务 / 出口探测）同样经该端口，不得直连冒充经过隧道的结果。
- §16.i② 的 User-Agent 平台段在鸿蒙写 `HarmonyOS <系统版本>`，即 `Zephyr/<App 版本> (HarmonyOS <系统版本>) clash.meta mihomo/<内置 mihomo 版本>`；其余请求参数（超时、32 MB、5 跳、SSRF 校验与 `fetchTarget` / `isPublicFetchAddress`）与两端相同。core-ohos 需转发 `fetchTarget` / `isPublicFetchAddress`（同名，§14.w"鸿蒙 core 绑定"的规则）。
- 回环 mixed 端口的鉴权与端口选择同 17.c E12 行；实现前（M1–M5）鸿蒙只在未连接时拉取，已连接时的手动更新**提示"断开后更新"或排队到断开**，不得绕过 SSRF 校验直连。

### 17.e 导航结构（决定）
- 鸿蒙**跟随 iOS / Android 现状与原型**：**没有底部 Tab**，结构是单一首页 + 资料库 sheet + 底部指令栏（`design/notes/mobile-design-spec.md` §3，审计 U34 已废弃 4 Tab 草案）。依据：iOS `RootView` 为 `NavigationStack`（首页）+ sheet（资料库 / 场景 / 今日等）；Android `AppRoot` 为 `NavHost`（起点首页）+ 资料库浮层，均无 Tab 栏。
- 节点、订阅、规则、设置、日志等从资料库 sheet 进入二级页（返回到资料库），与两端一致。#246 现在的底部 Tabs（首页 / 节点 / 资料库 / 设置）需改成此结构；可在 M 阶段内完成，不阻塞其他工作。

### 17.f 内部深链（决定：不入契约，平台本地）
- 契约内的外链只有 §15 导入载荷与 §16.e⑦ 的四个 scheme（`zephyr://import…`、`clash://`、`clashmeta://`、`mihomo://`），三端都必须支持且行为相同（先解析、确认面板、从不自动导入）。
- `zephyr://connect`、`disconnect`、`toggle`、`mode/*`、`scene/<id>`、`nodes?q=` 等**内部动作链接不入契约**：目前只有 iOS 实现（`DeepLink.swift`，供小组件 / 实时活动 / 快捷指令用），Android 只注册了 `zephyr://import`，两端不一致，强行统一没有收益。各端按需自定，属平台本地。
- 鸿蒙若为服务卡片等加内部链接，要求：① 不得占用 `zephyr://import`；② 会改变状态的链接（连接 / 断开 / 切模式）来自外部时必须先让用户确认，或只接受带本机令牌的链接（与 iOS `DeepLinkPolicy` 同思路）；③ 卡片优先用 `postCardAction` 的 router / call 事件直达 Ability，不经 URL。

## 18. v0.6 追加（2026-11-21，设计评审执行，只追加）
依据：2026-11-21 设计评审（看板 #1）中"先说人话再给数"与"状态除了颜色再给一个形状或一个字"两条借鉴。本节只追加字段与文案，不改任何已有名称；三端（iOS / Android / 鸿蒙）同规则，差异见 18.c。

### 18.a 节点页头部判断句：`NodeIndex.reachableCount`（可选）
```
record NodeIndex { total: Int64, sections: [RegionSection], testedCount: Int64, reachableCount: Int64? }   // reachableCount 为 v0.6 追加，可选
```
- 定义：`reachableCount` = 与 `testedCount` **同一有效期**（§15.e `latencyFreshMillis`，默认 24 h）内、最近一次样本 ms ≥ 0 的节点数，只数仍在库中的节点。取值 = `nodeFunnel(nowMillis, latencyFreshMillis, thresholdMs).reachable`（§15.c；`thresholdMs` 不影响 `reachable`，传 `latency.threshold-slow` = 200 即可）。
- **核心不新增导出**：`NodeIndex` 由平台组装（iOS `CoreEngine.nodeIndex()`、Android `CoreEngine.nodeIndex()`、鸿蒙 core-ohos 同名转发），组装时多调一次 `nodeFunnel`；可与场景 sheet 的漏斗共用节流（同一 `nowMillis` 窗口内复用结果）。
- `null` = 取不到（`nodeFunnel` 抛错、旧 Mock 未实现）。此时只显示"已检测 N"（N = `testedCount`），**不得**用别的数顶替 `reachable`。
- **同一快照**：有 `reachableCount` 时，判断句里的"已检测 N"取**同一次** `nodeFunnel` 返回的 `tested`，不取另外读的 `testedCount`。两次分开读缓存，中间若有测速回写，可能出现 reachable > tested；而且 `testedCount` 会把已删除订阅的旧样本算进去，`nodeFunnel` 不会。同一次调用能保证 `reachable ≤ tested`。`NodeIndex.testedCount` 的原定义不变，其他地方（扫描进度等）照旧用它。界面不做"x / N"分数或百分比。
- **索引加载失败不等于未检测**：`nodeIndex` 失败或核心不可用时（各端现在会返回全 0 的 `NodeIndex`），平台必须走页面错误态（§16.b 的 PageErrorBanner / 空状态），**不显示**判断句，尤其不能显示"尚未检测…"那一行。判断依据是加载结果本身（失败或成功），不是数字恰好为 0。
- Mock（mock-spec）：`reachableCount` = mock 延迟表中有效期内 ms ≥ 0 的个数，按 mock 数据算，不另编。Mock 的 `nodeFunnel` 也要按 `maxAgeMillis` 过滤：样本时间戳记为写入时刻，过期样本不计入 `tested` / `reachable`。

头部文案（大数字仍是 `total`，判断句放在大数字下方一行，取代原来单独的"已检测 N"）：

| 条件 | zh | en |
|---|---|---|
| `reachableCount != null` 且 funnel `tested > 0` | 可连通 {reachable} · 已检测 {tested}（两个数来自同一次 `nodeFunnel`） | {reachable} reachable · {tested} tested |
| `reachableCount == null` 且 `testedCount > 0` | 已检测 {tested} | {tested} tested |
| 索引加载成功且 `testedCount == 0` | 尚未检测，停止滚动后自动测可见节点 | Not tested yet — visible nodes are tested when you stop scrolling |
| 索引加载失败 / 核心不可用 | 不显示判断句，走页面错误态 | 同左 |
| 搜索结果页（`queryNodes` 非空） | 不显示判断句，保持现有"{total} 个结果 · 用时 x ms" | 同左 |

- "可连通 / 已检测"用 18.b 的术语 `reachable` / `tested`；数字格式按 §16.e（千分位、大数缩写规则同大数字）。其余 12 种语言由各端按术语与 CLDR 复数自行翻译，句式不得改成分数。
- 颜色：判断句整行 `screen.t2`；`reachable` 数字可用 `screen.t1` 强调。`reachableCount == 0 && testedCount > 0` 时数字用 `screen.red-text`（v0.6 tokens，浅色 #D70015 / 深色同 `screen.red`）并照样写"可连通 0"，不换成图标。
- 这一行**不是** "A · B · C" 中点串联的豁免：每屏只此一处中点（见 `design/notes/mobile-design-spec.md` 分隔符规则）。

### 18.b 状态文字术语（状态不只靠颜色）
`contract/i18n/glossary-v1.json` 追加 9 条术语（en / zh 定稿，其余 12 种语言为 A 起草、待母语审校，`keys` 待各端接入后补；鸿蒙由 `tools/gen-harmony-i18n.mjs` 生成为 `ZTerm.stateOk` 等）：

| 术语 key | zh | en | 用在哪里（形状 + 文字，颜色只做加强） |
|---|---|---|---|
| `state.ok` | 正常 | Normal | 无障碍标签 / 小组件、服务健康行"正常"；界面上一般不写，靠缺省 |
| `state.slow` | 较慢 | Slow | 延迟 ≥ 200 ms：数值照常显示（`latency.slow`），无障碍标签追加"较慢"；场景候选列表的刻度条图例 |
| `state.timeout` | 超时 | Timed out | 延迟 = −1：**写"超时"两个字**，不再只显示红色"—"或"×"；节点行宽度不够时可写"超时"缩略为图标 ✕ + 无障碍标签 |
| `state.untested` | 未测 | Untested | 未测延迟显示 "—"（`latency.unknown` = t3），无障碍标签"未测"；不得用 t4 或"···" |
| `state.expiring` | 即将到期 | Expiring soon | 订阅剩余 ≤ 3 天（§16.e 到期规则）：琥珀**圆点** + 到期日期；只给日期或圆点上色，不整行染色 |
| `state.expired` | 已过期 | Expired | 订阅已过期：红圆点 + "已过期" |
| `state.failed` | 失败 | Failed | 订阅更新失败、场景重测失败、导入失败的行内状态（连接失败仍用 `status.failed`"连接失败"） |
| `reachable` | 可连通 | Reachable | 18.a 节点页判断句、场景漏斗第三级 |
| `tested` | 已检测 | Tested | 18.a 节点页判断句 |

规则：
1. 每个**非正常**状态（较慢、超时、未测、即将到期、已过期、失败）至少有 **形状或文字之一** 与颜色同时出现：圆点（●）、✕、进度条位置，或上表文字。**正常是缺省状态**：不加任何标记，数值本身就是信息。于是去掉颜色以后，有标记就是异常，没有标记就是正常，色盲或灰度下仍能分辨。较慢（≥ 200 ms）属于例外：它的读数本身带数值，界面上不另加字，但无障碍标签必须追加「较慢」，场景 sheet 的刻度条用位置（200 ms 长刻右侧）表达。
2. 浅色模式下状态色作**文字**一律用 v0.6 的文字色（`screen.amber-text` / `green-text` / `red-text`，或已改值的 `latency.slow` / `latency.timeout`）；原 `screen.amber` / `green` / `red` 只给圆点、进度条、图标填充。
3. 小组件、锁屏、灵动岛 / 服务卡片同规则（例："连接失败 · 轻点查看原因"副标题用 t2，失败状态由红圆点 + "连接失败"表达）。

### 18.c 三端列（含鸿蒙）
| 项 | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| `reachableCount` | `CoreEngine.nodeIndex()` 加一次 `nodeFunnel`；`ZephyrKit.NodeIndex` 加可选字段 | `CoreEngine.nodeIndex()` 同上；`Model.kt` `NodeIndex` 加 `reachableCount: Long?` | core-ohos 已需转发 `nodeFunnel`（§14.w 规则）；Mock 引擎按 18.a 算 |
| 头部判断句 | 节点页 header | 节点页 header | 节点页 header（同两端，§17.e 导航不变） |
| 状态术语 | xcstrings 用 18.b 术语，补 `keys.ios` | strings.xml，补 `keys.android` | `ZTerm.*`（已生成，合并 resources 即可） |
| 无障碍标签 | VoiceOver `accessibilityLabel` | TalkBack `contentDescription` / `stateDescription` | `accessibilityText` / `accessibilityDescription` |

## 19. v0.7 追加（2026-11-22，场景漏斗，core-mobile 已实现，只追加）
依据：看板 #1 iOS 01:16 问题 1（J-1 首页迷你漏斗用全局 `nodeFunnel`，每个场景行画出来都一样）。A 决定：**按场景取**。场景候选的过滤逻辑（当前节点所在地区 + §15.h 节点过滤）本来就在核心里，新增一个导出即可，不改 `nodeFunnel`。

### 19.a `sceneFunnel`
```
sceneFunnel(sceneId: String, nowMillis: Int64, maxAgeMillis: Int64, thresholdMs: Int32) throws -> NodeFunnel   // 记录类型同 §15.c
```
- 范围 = 该场景 `sceneCandidates(sceneId, nil, …)` 的取数范围：当前节点所在地区（`Scene.scanQuery`），且遵守场景节点过滤（`nodeFilter = uhd` 时只数 4K 节点）。不受 50 个候选上限影响。
- 字段：`sourceCount` = 全部订阅数（与 `nodeFunnel` 相同）；`poolSize` = 范围内节点数（不看测速）；`tested` / `reachable` / `underThreshold` / `thresholdMs` 口径同 §15.c，只数范围内、仍在库中的节点。保证 `underThreshold ≤ reachable ≤ tested ≤ poolSize`。
- 场景尚未选节点（地区未知）：返回 `poolSize = tested = reachable = underThreshold = 0`，不抛错；平台照 `mobile-design-spec.md` §9.3「数据没取到」处理：迷你漏斗不画，显示原文字。
- 未知 `sceneId` 抛 `SceneNotFound`；节点库未加载时与 `nodeFunnel` 一样抛错。
- 新鲜度：首页传与场景候选相同的有效期（§15.e `latencyFreshMillis`），`thresholdMs` 传 `latency.threshold-slow` = 200。
- 与 `Scene.available` 的关系：`available` 是前 50 个候选里可连通的个数（"n 个可用"文字），`sceneFunnel.reachable` 是整个范围的可连通数，二者可以不同；迷你漏斗只显示 `underThreshold` 数字（§9.3），不要把两者混用。
- 场景 sheet 的完整漏斗：**仍用全局 `nodeFunnel`**（lede「检测自 {sourceCount} 个订阅中的 {poolSize} 个节点」讲的是整个节点库），本节不改。
- 性能：一次地区查询（命中查询缓存）+ 一次遍历延迟缓存，与 `nodeFunnel` 同级；首页 N 个场景卡各调一次即可，可与 `scenes()` 刷新同节流。

### 19.b 三端列（含鸿蒙）
| 项 | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 数据 | `CoreEngine` 转发 `sceneFunnel`（绑定已重新生成）；Mock 按 mock 候选（同地区 + 4K 过滤）算，不另编 | `CoreEngine` 转发 `sceneFunnel`；Mock 同左 | core-ohos 同名转发 `sceneFunnel`（§14.w 规则，`index.d.ts` 补声明）；Mock 同左 |
| 首页场景卡 | 迷你漏斗（§9.3）每个场景行用各自的 `sceneFunnel`；接入前过渡：只在**当前场景卡**画一条全局 `nodeFunnel` 漏斗，其余行保留「n 个可用」文字 | 同左 | 同左（M 阶段跟进） |
| 取不到 / `poolSize == 0` | 不画迷你漏斗，显示「n 个可用」 | 同左 | 同左 |


## 20. v0.8 追加（2026-11-25，内核地理数据 / 启动不再卡 90 秒，#1，只追加）

### 20.a 现象与原因
订阅含 `GEOIP` / `GEOSITE` 规则（或 DNS `fallback` + 默认 `fallback-filter.geoip`、`nameserver-policy` 的 `geosite:`）时，mihomo 解析配置要读内核目录（`zm_start` 的 `home_dir`）里的 `geoip.metadb` / `GeoSite.dat`；没有就从 `geox-url` 现场下载，超时写死 90 秒。大陆网络在 VPN 起来前常连不上 GitHub，`zm_start` 卡 90 秒后报 `can't download MMDB … context deadline exceeded`。核心 `geoSources` / `compileGeo`（§14.v）下载到 `core/geo/` 的文件只给规则页用，mihomo 不读。

### 20.b mihomo-mobile（`zm_start` / `zm_reload` 前置检查）
- 解析前先算配置要用的地理数据文件（规则与 sub-rules 里的 `GEOIP` / `SRC-GEOIP`（`LAN` 除外）、`GEOSITE`、`IP-ASN`；DNS 同上）。都在且有效 → 不联网。
- 缺失或损坏 → 在**总时限**内（默认 15 s）从配置的 `geox-url` 下载，写临时文件、校验后改名；下载走 `zm_set_socket_hook`（若装了）。
- 仍拿不到 → 立即返回错误串，以 `geodata missing:` 开头，写明文件名、哪类规则要用、内核目录、下载地址与原因。平台把它原样写进日志 / 首页错误详情，不要再自动重试同一配置。
- `void zm_set_geodata_timeout(int64_t ms)`：改上面的总时限；`0` = 只用本地文件、不下载（缺了立刻报错）；负数恢复默认 15000。
- `geodata-mode: true` 时 GEOIP 读 `GeoIP.dat`，否则读 `geoip.metadb`；`GeoSite.dat` 两种模式都用。

### 20.c core（运行时配置与种子）
- `runtimeConfig` 给订阅**没写**的 `geox-url` 键补国内可达镜像 `https://testingcf.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@release/{geoip.dat, geosite.dat, geoip.metadb, GeoLite2-ASN.mmdb}`；订阅写了的保持不动；`geodata-mode` 跟订阅走。`geoSources` 的默认下载地址同样换成该镜像。
- `seedKernelGeodata(kernelHome) -> [String]`：把核心已有的 `geo/geosite.dat` → 内核目录 `GeoSite.dat`、`geo/geoip.dat` → `GeoIP.dat`（只拷内核目录里没有的，名字不区分大小写；先写临时名再改名），返回拷入的文件名。平台在每次 `zm_start` 前调用即可（文件已在时几乎无开销）。

### 20.d 平台（推荐做法，三端）
1. 随安装包分发 `tools/fetch-geodata.sh` 拉下的固定快照（`geoip.metadb` + `GeoSite.dat`，sha256 见 `tools/geodata.lock`），首次启动 / 升级后若内核目录里没有就拷进去（Android：`assets/geodata/` → `filesDir/mihomo/`；iOS：App bundle → App Group 内核目录；鸿蒙：rawfile → 内核目录）。做法与体积说明见 `docs/geodata.md`。
2. 每次 `zm_start` 前调 `seedKernelGeodata(内核目录)`。
3. `zm_start` 返回 `geodata missing:` 时：显示错误详情（不是只显示「连接失败」），不立即自动重连。

## 21. v0.9 追加（2026-11-26，Android 非 root 起 TUN 不再读 packages.xml，#1，只追加）

### 21.a 现象与原因
S25 Ultra（Android 16，非 root）上 `zm_start` 后日志 `Start TUN listening error: build android rules: read packages list: open /data/system/packages.xml: permission denied`，TUN 没起来。mihomo v1.19.33 的 `listener/sing_tun/server.go` 在建 TUN 前**无条件**调 `buildAndroidRules`，`server_android.go`（`android && !cmfa`）里 `getPackageManager()` → sing-tun `PackageManager.Start()` 读 `/data/system/packages.xml`；新系统普通应用无权读。另外 mihomo 的 `ReCreateTun` 只记日志不返回错误，所以平台要按 §20 之后的做法从日志里捕获 `Start TUN listening error`（Android 已做）。

### 21.b mihomo-mobile（补丁 `mihomo-mobile/patches/android-package-rules.patch`，只在 Android 构建时打）
- 只有 tun 配了 `include-package` / `exclude-package` 时才创建包管理器（读 packages.xml）；都没配 → 不碰 packages.xml，`include-android-user` / uid 规则照常生效。
- 配了包名但读不到 → TUN 启动失败，错误写明 `tun include-package/exclude-package need the Android package list (/data/system/packages.xml), which this app cannot read; remove include-package/exclude-package or use include-uid/exclude-uid`（不悄悄丢掉分应用规则，以免走错应用）。
- 按进程 / 包名匹配（`PROCESS-NAME` 等）时拿不到包列表 → 静默返回错误，mihomo 保留已查到的 uid 与进程路径，不刷日志。
- iOS、鸿蒙、桌面构建不受影响（鸿蒙仍只打 `gvisor-fstat-tun.patch`）。补丁清单在 `mihomo-mobile/patches/series`，`tools/build-mihomo.sh android` 在临时目录里打补丁再 `-replace`，仓库 `go.mod` / `go.sum` 不变；CI core 作业 `tools/build-mihomo.sh check-patches` 校验每个补丁能打上、`go vet`（含 `GOOS=android GOARCH=arm64`）并在 linux 上跑补丁自带的测试。

### 21.c 平台
- 无需改动。core 生成的运行时配置不写 `include-package` / `exclude-package`；平台若将来要做分应用代理，用系统 VPN API（Android `VpnService.Builder.addAllowedApplication` / `addDisallowedApplication`），不要写进 mihomo 的 tun 配置。
- 升级 mihomo 版本时补丁须能干净打上（`check-patches` 会失败提示），否则先改补丁。

## 22. v0.10 追加（2026-11-26，生效订阅切换 / 错误详情，#1，只追加）

### 22.a `setActiveSubscription`
回应 #1 真机反馈第 2 条（B 23:07、C 22:01）：用户找不到切换当前订阅的地方。§14 的定义不变——**生效订阅 = 订阅列表第一个**，运行配置、规则页第 2 层同源；本节只补一个调整顺序的接口。

```
setActiveSubscription(id: String) throws -> [Subscription]   // 移到第一位，返回调整后的列表
```
- 核心 `MobileCore.setActiveSubscription(id)`：把该订阅移到列表第一位并落盘，其余订阅相对顺序不变；随后同步第 2 层订阅规则并热加载规则（同 `syncSubscriptionRules`）。已是第一位时不写盘。节点库不重建（各订阅的节点本来都在库里）。
- 不存在 → `SubscriptionNotFound` → `subscription_not_found`。
- 平台：订阅列表点选某行即调用；隧道运行中随后用新的第一个订阅重写配置并 `reloadConfig`（失败按 §16.b③）。列表当前行显示「使用中」标记（文案走 glossary）。第一个订阅自动生效、删除生效订阅后回退到下一个，核心已保证，平台不另存「当前订阅 id」。
- MockEngine：同语义（移到第一位）。

### 22.b 错误详情（U27 修订）
B 在 #1（11-25 23:50）请 A 定夺：首页可展开的「错误详情」显示 `ZephyrError.message` / 内核日志尾部原文，与 U27 冲突。**定：修改 U27，允许折叠的「错误详情」显示原文，但必须先脱敏。**
- 标题与正文提示照旧按 code 本地化（§0.5）；原文只出现在默认折叠的「错误详情」里，作为排障补充，不作为用户主要看到的说明。
- 显示前一律经核心顶层函数：
```
redactDiagnostic(text: String) -> String
```
  折叠空白；`http://` / `https://` URL 换成 `redactUrl` 的脱敏形式（去掉 token、路径与凭据）；截断到 240 字（超出加 `…`）。三端（含鸿蒙）调用同一函数，不各自实现。
- 日志页与「分享日志」保持现状（§16.c U19），不受本节影响。
- 其余位置（Toast、横幅、通知、小组件）显示 `message` 原文仍按缺陷处理。

## 23. v0.11 追加（2026-11-27，S25 微信 / QQ 直连排障，#1 C 18:40 / 19:08，只追加）

### 23.a 默认 DNS fallback 改为空
旧默认 `fallback: ["https://1.1.1.1/dns-query"]` 由 mihomo 直连拨号，大陆不可达；非 CN 或空结果要等它超时，走代理的 UDP（QUIC）因本地解析超时失败、境外 GEOIP 匹配首包变慢（C 日志 18:31:14 / 27 / 37）。
- §13 默认值改为 `fallback: []`。三端与 MockEngine 同步改默认值。
- 迁移由核心做：`DnsSettings.fallback` **恰好等于**旧默认（单项 `https://1.1.1.1/dns-query`）时，运行配置按空处理（核心 `LEGACY_DEFAULT_FALLBACK` / `effective_fallback`）。平台不必各自迁移已存设置；设置页显示可以照旧，下次保存时写成空即可。用户自己改过的值（含 `#组名` 经代理写法）原样使用。
- 订阅自带 `nameserver` / `fallback` 仍被 Zephyr 设置整段替换（不变）；是否改为「订阅写了就不覆盖」另议，本节不改。

### 23.b Android 上进程识别一律关
Android 普通应用拿不到连接所属进程（SELinux 拒 NETLINK_INET_DIAG 与 /proc/net；未配 include/exclude-package 时不读包列表，§21），`PROCESS-NAME` / `PROCESS-PATH` 本来就不会命中，`strict` 只会让每条连接白白查一次。核心在 Android 构建上无论 `RuntimeOptions.findProcess` 传什么都写 `find-process-mode: off`；iOS 照旧由平台传 false。规则页对 PROCESS 规则的展示不变。

### 23.c `runtimeConfigNotes`
```
runtimeConfigNotes(subscriptionId: String) throws -> [String]
```
返回该订阅里被运行配置**原样保留**、会影响解析或直连目的地的键名：`dns.default-nameserver`、`dns.direct-nameserver`、`dns.direct-nameserver-follow-policy`、`dns.nameserver-policy`、`dns.proxy-server-nameserver`、`dns.fallback-filter`、`dns.respect-rules`、`dns.fake-ip-filter`、`dns.use-hosts`、`dns.use-system-hosts`、`hosts`、`sniffer(enable=…)`、`sniffer.<协议>.override-destination`。只有键名和开关，不含取值。不存在 → `subscription_not_found`。
- 平台：`start` / `reloadConfig` 前调用一次，非空时打一行 info 日志 `runtime config keeps subscription keys: …`；不进 UI。

## 24. v0.12 追加（2026-12-28，解锁检测，#1，设计见 docs/plan-3.0/unlock.md，只追加）
节点详情的「解锁检测」：对某个节点的出口，读取各 AI / 流媒体服务**自己的判定**（错误码、跳转到「本地区不可用」页、服务填写的地区字段），不用第三方 GeoIP。检测逻辑整份复用桌面 `vendor/zephyr/crates/unlock`（zephyr-unlock，只读子模块），移动端不另写规则；规则随子模块升级同步，漂移由桌面 unlock-drift.yml 每天检测。本节自成一体，不依赖其它 v0.12+ 小节。

### 24.a 类型
```
enum UnlockVerdict  { available, restricted, partial, undetermined }   // partial：如 Netflix 仅自制剧；undetermined：挑战页 / WAF / 限流 / 网络错误 / 超时
enum UnlockBasis    { serviceResponse, officialList, inferred, none }  // 由强到弱；officialList = 服务边缘报的国家对照官方支持列表
enum UnlockCategory { ai, streaming }
enum UnlockSurface  { web, app, api, cli, ide, stream }
record UnlockSpec     { id: String, name: String, category: UnlockCategory, surface: UnlockSurface }
record UnlockEvidence { request: String, observed: String }           // "GET api.openai.com/v1/models" / "401 {…}"，已截断
record UnlockResult {
  id, name: String, category: UnlockCategory, surface: UnlockSurface,
  verdict: UnlockVerdict, basis: UnlockBasis,
  region: String?,          // ISO 3166-1 alpha-2；来源见 evidence
  reason: String?,          // 服务给的原因（unsupported_country_region_territory / app-unavailable-in-region / originals_only），或无判定的原因（timeout / google_sorry）
  noteKey: String?,         // 提示语的稳定键（codex_inherits_api 等），平台按桌面 i18n 同名键翻译；不带英文原文
  evidence: [UnlockEvidence],
  elapsedMs: UInt64,
  verifiedAt: String,       // 规则最近一次在真实出口上确认的日期 YYYY-MM-DD
  ruleStale: Bool           // 规则超过桌面 STALE_AFTER_DAYS 未确认：服务可能已改答法，UI 弱化显示
}
```
字段与桌面 `CheckResult` 的 JSON 一一对应（snake_case → camelCase；不含 `note` 英文与 `verification`）。映射对拍桌面共享样本 `vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json`（core-mobile `unlock::tests::fixture_maps_to_contract_records`）；平台 Mock 可直接用这份样本的 5 条做固定返回。

### 24.b 接口
```
unlockCatalog() -> [UnlockSpec]                                        // 顶层函数；全部检测项，按展示顺序
MobileCore.unlockProbeDefinition(nodeId: UInt64) throws -> String       // 单节点代理定义，JSON 数组一项（name = id 十六进制），与 latencyTestBatch 同格式；找不到 → not_found
object UnlockRunner {
  new()
  run(proxyUrl: String, ids: [String], perCheckMs: UInt32) throws -> [UnlockResult]   // 阻塞；平台放后台线程
  cancel()
}
MobileCore.recordUnlock(nodeId: UInt64, results: [UnlockResult], nowMillis: Int64)    // 覆盖该节点旧结果；落盘，最多 256 个节点
MobileCore.unlockResults(nodeId: UInt64, maxAgeMillis: Int64) -> [UnlockResult]       // 最近一次结果；未检测或超龄（≤0 = 不限）→ []
```
- `proxyUrl`：`socks5h://<user>:<pass>@127.0.0.1:<port>`（由 24.c 的返回拼成；socks5h 让域名在节点出口解析）。只收 socks5h / socks5 / http，其它 → `Invalid`。
- `ids`：`UnlockSpec.id`，空 = 全部；未知 id 忽略。结果按目录顺序。`perCheckMs`：每项时限，0 = 45000（同桌面），限制在 1000–120000。同时最多 6 项在途（桌面 MAX_IN_FLIGHT）。
- 单项失败（连不上、超时、被挑战）不抛错，体现为 `undetermined` + `reason`；`run` 只在参数错误（`Invalid`）或取消（`Cancelled`）时抛。
- `cancel()`：进行中的 `run` 立即返回 `Cancelled`；取消是粘性的，**一个 runner 只用于一次检测**，下次新建。同一 runner 并发 `run` → `Invalid`。
- 只跑了部分 id 时，平台先把新结果并入 `unlockResults` 的旧结果再 `recordUnlock`（核心整体覆盖，不合并）。
- TLS：核心只信任内置 webpki 根证书（Mozilla 列表），不用系统 / 用户自装 CA，也不读系统代理；Android 不需要 rustls-platform-verifier 的 JNI 初始化。
- 内存：最坏约 96 MB（单响应体上限 16 MB × 6 在途），**`UnlockRunner.run` 必须在 App 进程跑**，不能放 iOS NE（50 MB 上限）或其它受限进程。

### 24.c 单节点出站监听（mihomo-mobile，写入 libzmihomo.h）
```
char* zm_probe_listener_open(const char* proxy_json, int64_t idle_ms)   // 成功 {"id","port","user","pass"}，失败 {"error":"..."}；调用方 zm_free
int   zm_probe_listener_close(const char* id)                            // 1 = 已关闭，0 = 不存在（已空闲关闭 / 从未打开）
```
- `proxy_json`：`unlockProbeDefinition` 的返回（一项数组或单个对象）。按 `adapter.ParseProxy` 建临时出站（与 `zm_url_test` 同一种定义），不改运行配置、不依赖 `zm_start`、不 reload。
- 在 `127.0.0.1:0` 起 SOCKS5 监听：只接受用户名 / 密码认证（每次随机生成），只做 CONNECT（UDP ASSOCIATE / BIND 答 0x07），每个连接经该出站 `DialContext`。
- `idle_ms`：无连接持续这么久自动关闭；≤0 = 60000，上限 600000。进程内最多 8 个监听，每个最多 64 条连接（含出站侧）。关闭时断开全部已建连接。
- 平台流程：`unlockProbeDefinition` → `zm_probe_listener_open` → `UnlockRunner.run` → `recordUnlock` → `zm_probe_listener_close`（finally 里关；进程退出 / 空闲超时也会关）。

### 24.d 平台
- **iOS**：监听开在 NE 里（libzmihomo 只链进 PacketTunnel；只做转发，内存小，同 §14.z④），App 经 provider message 控制：
  `probeOpen(defFile)` → `{port,user,pass,id}`（定义写 App Group 文件，避免大消息）；`probeClose(id)`。Rust 探测在 App 进程（`ZephyrCore` 静态库，PacketTunnel 不链接 core-mobile，见 24.e）。隧道未连接时先不提供解锁检测（同 §14.w），按钮禁用并提示「连接后可检测」；第二期再考虑把 libzmihomo 链进 App。
- **Android**：监听在 VPN 进程（出站沿用自身包排除 / protect），经现有 IPC 拿到 `{port,user,pass,id}`；`UnlockRunner` 在 App 进程。
- **鸿蒙**：core-ohos 依赖 core-mobile 时 `default-features = false`，**`unlock` 默认不编进 libcore_ohos**。CI ohos 作业已验证 `--no-default-features --features unlock` 可交叉编译到 aarch64-unknown-linux-ohos（aws-lc-sys 走 CMake；须设 `CMAKE_TOOLCHAIN_FILE_aarch64_unknown_linux_ohos=$OHOS_NDK_HOME/build/cmake/ohos.toolchain.cmake`，因为 aws-lc-sys 默认按 `$OHOS_NDK_HOME/native/...` 找，而本仓库的 OHOS_NDK_HOME 已指向 native 目录）。D 需要时在 core-ohos 打开 `features = ["unlock"]`、在 core-ohos/build.sh 加上述变量，并在真机验证。出站已由 `zm_set_socket_hook` 覆盖。
- UI：verdict 用状态文字 + 颜色（不只靠颜色，§18）；`basis` 为 officialList / inferred 时标「推断」；`ruleStale` 弱化并提示「规则可能已过期」；`evidence` 放在折叠的详情里（不脱敏，均为公开服务的地址与状态码，不含凭据）。
- Logo：桌面 `crates/unlock` 附带的品牌图标是各品牌商标，**不受 Zephyr MIT 许可覆盖**；复制时连同 SOURCES.md 一起带上，THIRD_PARTY_NOTICES 注明「名义性使用、无关联」，遵守其展示规则。所有者 2026-12-29 决定与桌面一致直接使用：文件、`SOURCES.md` 与服务映射在 `contract/unlock-logos/`，加载失败回退到字母图标。

### 24.e 构建
- core-mobile 新增可选 feature `unlock`（依赖 zephyr-unlock、reqwest 0.13（rustls + aws-lc-rs + socks）、tokio current-thread 运行时、webpki-root-certs），**默认开启**：`default = ["uniffi", "unlock"]`，iOS xcframework 与 Android .so 都带上，体积约 +3–5 MB。
- iOS：`tools/build-ios-xcframework.sh` 产出的 `ZephyrMobileCore.xcframework` 只被 `ZephyrCore` 框架（App）与测试目标链接；`PacketTunnel` 只链接 `Zmihomo.xcframework`，不含 core-mobile，NE 体积 / 内存不受影响。
- `cargo clippy --no-default-features`（core-ohos 的依赖方式）不编译本模块。


## 25. v0.12 追加（2026-12-28，规则模式 DNS 分流防泄漏，移植桌面 92b2d229 / 01be1ed6，#1，只追加）
§24 为解锁检测（`docs/plan-3.0/unlock.md`），本节紧随其后。

### 25.a 现象与原因
§23.a 之后默认只有国内 DoH（`nameserver`），fake-ip 下规则需要 IP 时（`GEOIP,CN`、`IP-CIDR`）境外域名也拿去问国内解析器——查询内容泄漏给国内 DNS，且拿到的是被污染 / 就近解析的结果。用户若自己填了境外 `fallback`，mihomo 直连拨号它（大陆不通），又回到 §23.a 的超时问题。桌面 v2.6.x 的做法是让境外 DoH **经代理**解析、国内域名**直连**国内解析器。

### 25.b 触发条件（core `build_runtime_config_with`，全部满足才改写，否则 DNS 照旧）
1. `DnsConfig.nameservers` 非空，且生效 fallback（§23.a：恰好等于旧默认按空）非空。**默认设置（fallback 空）不触发**——本节不改 §13 / §23.a 的默认值。
2. fallback 每一项都能经代理：不是 `system` / `dhcp://` / `rcode:` / 回环地址；带 `#拨号器` 的必须是订阅里存在、且静态解析后走代理的组或节点（`#DIRECT`、网卡名 `#eth0`、`#RULES`、`#A&DIRECT` 都不算）。
3. 且下面任一成立：① fallback 全部显式带了合格的 `#拨号器`；② 最终规则的 `MATCH` 目标走代理；③ 能找到一个走代理的兜底组：先 select 组、再 url-test / fallback / load-balance 组（跳过 `hidden`、名为 `RULES` / `GLOBAL` 的），**Zephyr 场景注入的组排在订阅自己的组之后**，最后才是单个节点。
- "走代理"按订阅里的**静态**组判断（桌面读运行中内核的 `/proxies`，移动端生成配置时内核未必在跑）：select 组看 `default-selected`，否则第一个成员；自动组要求每个静态成员都走代理（含 `DIRECT` 成员即不算）；`use` / `include-all*` 视为有代理；`disable-udp`、HTTP / SSH 节点在需要 UDP 时不算（裸 IP / `udp://` / `quic://` / `#h3=true` 的 fallback 需要 UDP，普通 DoH / DoT 不需要）。用户在 App 里把 MATCH 组手动切到 DIRECT（`store-selected`）不在判断内：此时境外 DoH 跟随规则直连，非国内域名可能解析失败——与"全部直连"的选择一致，不另处理。
- 与模式无关：mihomo 的 `respect-rules` 拨号只看规则、不看 `mode`，所以规则 / 全局 / 直连三种模式生成同一份 DNS（`setMode` 热切换不必重写配置）。

### 25.c 改写结果（`dns` 段）
- `nameserver` = fallback 列表；MATCH 走代理时原样（跟随规则），否则每项加 `#<兜底组>`（空格编码为 `%20`，已有显式拨号器的保持不动，`h3=false` 等选项保留）。
- `respect-rules: true`；删除 `fallback`、`fallback-filter`。
- `proxy-server-nameserver`：订阅给了非空列表就保留，否则 = 国内 `nameservers`。
- `direct-nameserver`：同上；由核心补上时再补 `direct-nameserver-follow-policy: true`（订阅自己写了 follow-policy 就不动）。
- `nameserver-policy`：订阅自己的条目在前（展开 `<<`；订阅原来**没有** `respect-rules: true` 时，它的未带拨号器的服务器加 `#DIRECT`，保持原来的直连语义），再追加国内默认：
  - 有 GeoSite.dat：`geosite:cn`、`geosite:private` → 国内 `nameservers` 各加 `#DIRECT`（订阅已有该分类，含 `geosite:cn,private` 写法，就不重复加）。
  - 没有：`+.cn`、`+.xn--fiqs8s`、`+.xn--fiqz9s`、`*.lan`、`*.local`、`*.localhost`、`*.localdomain`、`*.arpa`（已有同名键或逗号键里出现过的跳过），并从订阅的 `nameserver-policy` / `proxy-server-nameserver-policy` 里去掉 geosite 段，免得 mihomo 为它下载 GeoSite.dat（§20）。
  - "有 GeoSite.dat" = `RuntimeOptions.kernelHome` 目录里有非空 `GeoSite.dat`（不区分大小写），**或**订阅本身已用到 geosite（规则 `GEOSITE,…` 或 DNS 策略里的 `geosite:`，内核本来就必须有它）。
- 订阅的其他 DNS 键（`default-nameserver`、`fake-ip-filter`、`use-hosts`、`proxy-server-nameserver-policy` 等）照旧保留（§23.c 的日志会列出）。

### 25.d 不触发时的补丁
- 订阅写了 `respect-rules: true` 却没有非空 `proxy-server-nameserver` → 用（被 Zephyr 设置替换后的）`nameserver` 补上。mihomo 对这种配置整份拒绝加载（`if "respect-rules" is turned on, "proxy-server-nameserver" cannot be empty`）。没开 `respect-rules` 时不动。

### 25.e 订阅解析的两处修复（同批移植）
- **JSON 格式 Clash 订阅**（BPB Panel 等 `JSON.stringify(config)`，桌面 ee823f6c / 5f90f3f1）：`normalize_body` 先按 JSON 读（`parse_json_clash_config`：对象且 `proxies` / `proxy-groups` 是列表才算；数字 `short-id` 保持原文；重复键取后者），去掉控制面键后转成 YAML 入库。其他 JSON（控制器回包、sing-box / Xray 配置）仍报 `subscription_invalid`。
- **`<<` 继承**（桌面 ff196c57）：合并 Zephyr 覆盖层前，只经 `<<` 继承的映射（如整段 `dns`）先写成显式副本，继承字段不丢；覆盖层删除的键（空 `fallback`、本地监听端口等）若仍经 `<<` 继承，写成显式 `null` 盖住。`dns` 段随后展开合并键。只经 `<<` 继承的 `rules` / `proxies` / `proxy-groups` 也按继承值参与场景注入，不再被 `MATCH,DIRECT` 顶掉。

### 25.f 接口
```
record RuntimeOptions { …, kernelHome: String? = null }   // mihomo 内核目录（zm_start 的 home_dir），只用来判断有没有 GeoSite.dat
```
UniFFI 字段带默认值，旧调用照常编译。

### 25.g 平台
| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 必须改动 | 无 | 无 | 无（若在 Rust 里直接构造 `RuntimeOptions`，补 `kernel_home: None`） |
| 建议 | `runtimeOptions(...)` 传 `kernelHome: AppGroup.coreDirectory.path`（`writeTunnelConfig` 的配置目录） | `runtimeConfig(...)` 传 `kernelHome = controllerSocket(ctx).parentFile.path`（`prepareGeodata` 的 home；它在 `runtimeConfig` 之前跑） | 接入真实核心后同样传内核目录 |
| 设置页 | fallback 输入框说明可改为"境外 DNS（经代理解析，防泄漏）"，文案走 glossary，非必须 | 同左 | 同左 |
- 不传 `kernelHome` 也安全：回落到后缀策略，不会多出 GeoSite.dat 下载；代价是 `qq.com` 这类不在 `.cn` 下的国内域名经境外 DoH（代理）解析，可能拿到非国内 CDN 地址。这也是本节不把默认 fallback 改回非空的原因：默认开启要等三端都传 `kernelHome`、真机确认 GeoSite.dat 在位之后再议。
- MockEngine 无需改动（不生成运行配置）。


## 26. v0.13 追加（2026-12-29，订阅覆写脚本，#1，设计见 docs/plan-3.0/script-override.md，只追加）
用户给某个订阅挂一段 JS（与桌面「覆写」的 JS 脚本同一套运行时与写法：定义 `main(config)`，返回改过的配置对象；可用 `utils.proxies|rules|groups`、`patch`、`log`、`env`、`store`）。用途：删 / 改名节点、加规则、调策略组。本节自成一体。

### 26.a 类型
```
enum OverrideScriptErrorKind { syntax, runtime, timeout, memory, bad_return, rejected, too_large, invalid_output, unsupported }
record OverrideScriptLog { level: String, message: String }        // level: debug / info / warn / error；最多 200 条，单条 ≤ 500 字
record OverrideScriptRun {
  ok: Bool,
  error: OverrideScriptErrorKind?,      // ok = false 时有值
  message: String?,                     // 引擎原文，只进日志 / 折叠的错误详情（§16.b ①、§22.b）
  logs: [OverrideScriptLog],            // 脚本 log.* 输出
  ignoredKeys: [String],                // 脚本改了、执行后被恢复的顶层键（26.d），只有键名
  durationMs: UInt32,
  nodeCount: Int64,                     // 生效正文的节点数（失败为 0）
  diff: SubscriptionDiff?,              // 见 26.b 各接口
  outputYaml: String?                   // 生效正文，只有 testOverrideScript 填
}
```
- `syntax`：QuickJS 编译失败（执行前先"只编译不执行"一次），或括号不配对；`runtime`：执行中抛异常；`timeout`：超过 3 秒（引擎中断 + 宿主墙钟）或死循环步数上限；`memory`：超过 32 MB；`bad_return`：没有 `main` 或返回的不是普通对象（数组 / Promise / null）；`rejected`：沙箱静态检查拒绝（`eval` / `Function` / `fetch` / `require` 等）；`too_large`：脚本 > 1 MB 或配置 > 10 MB；`invalid_output`：结果不是可用订阅（无节点、无法序列化）；`unsupported`：本构建不带脚本引擎（26.f）。

### 26.b 接口
```
overrideScriptSupported() -> Bool                                                     // 顶层函数；false → 平台隐藏「覆写脚本」入口
MobileCore.setOverrideScript(subscriptionId: String, source: String?) throws -> OverrideScriptRun?
MobileCore.overrideScript(subscriptionId: String) throws -> String?                   // 当前脚本源码，没有为 null
MobileCore.overrideScriptStatus(subscriptionId: String) throws -> OverrideScriptRun?  // 最近一次物化时的执行记录，没有脚本为 null
MobileCore.testOverrideScript(source: String, sampleYaml: String) throws -> OverrideScriptRun   // 试运行，不落盘
MobileCore.undoOverrideScript(subscriptionId: String) throws                          // 撤销最近一次 setOverrideScript（重载失败回滚用）
```
- 每个订阅最多一个脚本（v1 只支持 JS；桌面的 Prism YAML 覆写、全局作用域、排序、远程脚本、导入导出见 26.g）。
- `setOverrideScript(id, 源码)`：立即对该订阅的**原始正文**执行；成功则落盘脚本与生效正文（写盘中途失败则恢复原状后抛 `Io`），重建节点库、同步订阅规则（第 2 层），返回执行记录（`diff` 相对设置前的生效正文，`outputYaml` 为 null）。失败**什么都不改**（原脚本照旧），抛 `Invalid`，消息形如 `override_invalid: <类别>: <原文>`（类别即 `OverrideScriptErrorKind` 序列化名）。重建失败时回滚到原脚本与原生效正文后抛原错误。`source` 为 null 或空白 = 清除脚本，回到原始正文，返回 null。订阅不存在 → `SubscriptionNotFound`。
- 隧道运行中，`setOverrideScript` 成功后平台按 §16.b ③ 重写配置并 reload（与订阅更新相同）；重载失败调 **`undoOverrideScript(id)`** 回滚后抛 `core_crashed`。
- `undoOverrideScript`：原样恢复设置前的脚本、生效正文与 `overrideScriptStatus`，**不重跑脚本**（旧脚本在最近一次更新时被跳过也能恢复，不能用"再设一次旧源码"代替），随后重建节点库、同步订阅规则。只撤销本进程内该订阅最近一次成功的 `setOverrideScript`，且之后没有更新 / 删除该订阅、没有改别的订阅的脚本；否则（含连续撤销两次）抛 `Invalid` → `internal`。
- `testOverrideScript`：`sampleYaml` 按导入规则规整（base64 / JSON 同 `importSubscription`），无效 → `SubscriptionInvalid`；脚本失败**不抛错**，体现在返回值；成功时 `outputYaml` 是生效正文，`diff` 相对规整后的样本。编辑器保存前用它预览日志与节点 / 规则增减（样本用 `overrideScript` 所属订阅的当前正文，平台可从拉取缓存或让用户选订阅）。
- `overrideScriptStatus.ok = false`：最近一次**订阅更新**时脚本失败、已跳过（26.c），UI 在该订阅上标红并显示"脚本已跳过，其余照常"，点开看 `error` / `logs`。

### 26.c 执行时机（订阅物化）
- 生效正文 = 脚本(原始正文) → 恢复禁止键（26.d）→ `normalize_body`（去控制面键）。节点库、`runtimeConfig`、`runtimeConfigNotes`、场景候选、订阅规则（`001.zr`）**一律读生效正文**；`runtimeConfig` / 场景切换 / `reloadConfig` 不重跑 JS（便宜、确定）。
- 只在三处执行：`setOverrideScript`、`updateSubscription`、`previewSubscriptionUpdate`（预览按生效正文算差异，不落盘）。`importSubscription` 时还没有脚本。
- `updateSubscription` 原始正文与生效正文成对替换：任一写盘失败都恢复旧的一对后抛错。
- 订阅更新时脚本失败（含超时、内存、结果无节点）：**跳过脚本**，生效正文 = 新的原始正文，更新照常成功（不阻止连接），`overrideScriptStatus` 记失败；脚本保留，下次更新再试。
- 存储：`subs/<槽位>.override.js`、`subs/<槽位>.effective.yaml`（有脚本且最近一次成功时才有）；删除订阅一并删除。

### 26.d 安全与限制（与桌面的差异，登记在此，不作为缺陷）
| 项 | 桌面 | 移动端 |
|---|---|---|
| 时机 | 内核启动后改 `run_config.yaml`，再热重载 | 订阅物化时改订阅正文（26.c） |
| 可改的键 | 去掉控制面键与危险键，其余随意（含 `dns` / `tun` / `mode`） | 以下顶层键执行后**恢复为执行前的值**（原来没有就删），键名记入 `ignoredKeys`：`dns`、`tun`、`mode`、`hosts`、`external-controller*`、`external-doh-server`、`external-ui*`、`secret`、`port` / `socks-port` / `mixed-port` / `redir-port` / `tproxy-port`、`allow-lan`、`bind-address`、`lan-allowed-ips` / `lan-disallowed-ips`、`authentication`、`skip-auth-prefixes`、`listeners`、`tunnels`、`interface-name`、`routing-mark`、`log-level`、`ipv6`、`profile`、`<<`。这些由 Zephyr 设置 / App 管，之后照常经过运行配置的覆盖层与控制面清理 |
| 限制 | 5 秒 / 50 MB，用户可调 | **3 秒 / 32 MB，不可调**；脚本 ≤ 1 MB、配置 ≤ 10 MB；死循环步数与调用深度同桌面默认 |
| KV（`store`） | 每次运行新建内存库，同一批次内共享 | 每次运行新建，**不跨运行保留** |
| 沙箱 | QuickJS（无网络 / 文件 / 进程 API），删 eval / Function、锁构造器、冻结 API | 同（同一个 crate），另在执行前做只编译不执行的语法检查 |
- 大订阅（万级节点）YAML → JS 对象可能超过 32 MB：表现为 `memory`，订阅更新时按 26.c 跳过。
- 远程脚本只改代理配置，QuickJS 为纯解释器（无 JIT、无可执行内存），符合 App Store 2.5.2。

### 26.e 错误码
- `ErrorCode` 追加 **`override_invalid`**（脚本语法 / 沙箱 / 运行失败），文案按 `OverrideScriptErrorKind` 细分时由平台本地化，`message` 只进日志。
- §16.b ① 调用处覆盖追加一行：`setOverrideScript` 抛的 `Invalid`（消息以 `override_invalid:` 开头）→ `override_invalid`；其余 `MobileError` 按默认列（`SubscriptionNotFound` → `subscription_not_found`，`Io` → `internal` / `storage_full`）。`testOverrideScript` 的 `SubscriptionInvalid` → `subscription_invalid`。
- 未新增 `MobileError` 变体（三端穷举匹配不受影响）。

### 26.f 构建与运行位置
- core-mobile 新增可选 feature **`script`**（clash-prism-script 0.3.1 → rquickjs 0.15 / QuickJS-ng，用 cc 编译 C 源码），**默认开启**：`default = ["uniffi", "unlock", "script"]`。iOS xcframework 与 Android .so 都带上（估计每架构 +1–1.5 MB）。
- 只在 App 进程执行（iOS 主 App、Android App 进程、鸿蒙 App 进程）。iOS `PacketTunnel` 不链接 core-mobile（§24.e），NE 内存不受影响。iOS 后台刷新（BGAppRefresh）里更新订阅时单个脚本最多 3 秒（外加 1 秒宽限），超时按 26.c 跳过。
- rquickjs-sys 0.15 自带绑定不含 `*-apple-ios*` / `*-linux-android` / `*-linux-ohos`：这些目标经 Cargo 目标条件依赖打开 `rquickjs-sys/bindgen`，构建机需要 **libclang**。macOS（Xcode 自带）、Android（`cargo ndk` 设好 sysroot，libclang 用 runner 的 LLVM）、鸿蒙（`BINDGEN_EXTRA_CLANG_ARGS_aarch64_unknown_linux_ohos=--sysroot=$OHOS_NDK_HOME/sysroot`）。主机（macOS / Linux x86_64 / aarch64）用自带绑定，不需要 libclang。
- 鸿蒙：core-ohos 依赖 core-mobile 时 `default-features = false`，**`script` 默认不编进 libcore_ohos**，`overrideScriptSupported()` 返回 false、`setOverrideScript` 抛 `override_invalid: unsupported`。CI ohos 任务另有一步（不阻塞）交叉编译 `--features script` 验证；D 需要时在 core-ohos 打开 `features = ["script"]`。

### 26.g 未做（后续，与桌面覆写管理对齐时再追加）
- 桌面的覆写列表模型（`OverrideItem`：多脚本、全局 / 指定订阅作用域、排序、远程 URL、Prism YAML）与 `exportOverrides` / `importOverrides`（桌面导出 JSON 互通）。v1 只有"每订阅一段 JS"。
- 平台 UI（B / C / D）：订阅详情里「覆写脚本」入口（`overrideScriptSupported()` 为 false 时隐藏）；等宽编辑器，保存前 `testOverrideScript` 显示日志、`ignoredKeys`、节点 / 规则增减；保存 = `setOverrideScript`，清除 = 传 null；`overrideScriptStatus.ok = false` 标红；首次启用时提示"脚本可修改节点与规则"。MockEngine：`overrideScriptSupported` = false 或返回固定成功记录均可。

## 27. v0.14 追加（2026-12-29，内核选择 / 3.0 多内核，#1，设计与原型见 docs/plan-3.0/README.md §3、docs/plan-3.0/multikernel-findings.md（原 PR #358 kernels-proto/FINDINGS.md），只追加）
3.0 起同一个 App 里有两个内核：**mihomo（默认）** 与 **sing-box**（experimental/libbox），用户可选。两者编进**同一个** Go 库（`libzmihomo.so` / `Zmihomo.xcframework`，库名不变），`zs_*` 与 `zm_*` 并列导出；一个进程只有一个 Go 运行时，所以不存在"两个库"。订阅、场景、覆写、脚本覆写（§26）都仍以 **Clash YAML** 为唯一真源（canonical），sing-box 的 JSON 由 core 从同一份 canonical 渲染。本节自成一体；§26（订阅覆写脚本，#361）已先合入，两节互不依赖。

### 27.a 内核 id、默认与选择持久化
```
enum KernelKind { mihomo, singbox }          // 序列化名；core 读入时把桌面写法 "sing-box" 视为 singbox
record KernelSelection { kind: KernelKind }  // 默认 mihomo
```
- 设置项 `kernel`（§16.c 追加一行）：默认 `mihomo`；选项 = `availableKernels()`（27.b）；改动后生效方式 **需重连**（切内核 = 停当前内核 → 用新配置起另一个，不做热切换）。
- 持久化：core 的设置存储（与 §16.c 其它字段同处，iOS 在 App Group，扩展只读），键 `kernel`。读到当前构建没有的内核（例如从 Android 备份恢复到 iOS）时**按 mihomo 处理并保留原值**，UI 显示"此设备不支持 sing-box，已使用 mihomo"（glossary 新键 `kernel.unavailable_fallback`，文案见 `contract/i18n/copy-3.0.md`）。
- 暂不做按订阅覆盖内核（桌面 `KernelSelection::for_profile`）；需要时只追加 `Subscription.kernel: KernelKind?`。
- 桌面的 `Flavor`（release / alpha）移动端不暴露，固定 release。

### 27.b 能力矩阵
**构建层（哪个平台有哪个内核）**——`availableKernels() -> [KernelKind]` 由平台按自己的构建答（库里 `zs_version()` 非空 = 有 sing-box），core 不猜：

| | Android（C） | iOS（B） | 鸿蒙（D） |
|---|---|---|---|
| mihomo | ✓ | ✓ | ✓ |
| sing-box | ✓ 3.0（合并变体，27.g） | **门控**：等 PacketTunnel 内存实测（合并后 .a +52 MiB，NE 约 50 MB 上限） | ✗ 3.0 不上（sagernet/gvisor fstat 补丁、静态 TLS 待 D 验证） |

**内核层（UI 按它灰显 / 改策略）**——`kernelCaps(kind) -> KernelCaps`，移动端只取桌面 `zephyr-kernel` `KernelCaps` 的这些字段（同名 camelCase）：
```
record KernelCaps {
  kind: KernelKind
  reloadIsDisruptive: Bool        // mihomo false（PUT /configs 进程内换）；sing-box true（zs_reload = 停 + 起，断开现有连接）
  runtimeModeSwitch: Bool         // 两者 true（sing-box 经 clash_mode 规则 + PATCH /configs）
  groupKinds: [String]            // mihomo select/url-test/fallback/load-balance；sing-box 只有 select/url-test
  proxyProvidersApi: Bool         // mihomo true；sing-box false（provider 由 core 渲染时展开）
  rulesView: native|canonical     // sing-box = canonical：规则页显示 canonical 规则，不读内核 /rules
  geodata: dat_mmdb|rule_set_srs  // sing-box 不读 GeoIP.dat / GeoSite.dat（§20 的预检、seedKernelGeodata 只对 mihomo）
  unsupportedNodeTypes: [String]  // 该内核跑不了的 canonical 节点 type（见 27.e）
}
```
| 功能 | mihomo | sing-box |
|---|---|---|
| 场景 select 组切换（`MihomoClient.selectInGroup`，§3） | ✓ | ✓（select 组同样走 PUT /proxies/{group}） |
| fallback / load-balance 组 | ✓ | 渲染成 url-test 或 select（桌面 render 决定），UI 组类型按渲染后显示 |
| 延迟测试 / `zm_url_test` / 解锁检测 `zm_probe_listener_*`（§24） | ✓ | ✓——这些导出用库里的 mihomo 出站实现，**不依赖正在跑的内核** |
| `zm_memory` / `zm_set_memory_limit` / `zm_free_os_memory` | ✓ | ✓（Go 运行时全局，两内核共用） |
| `zm_logs` | ✓ | ✗（sing-box 日志走 clash_api `/logs`，第二步接） |
| 本地代理 `localProxy*`（§14.z） | ✓ | ✓（渲染成 mixed 入站） |
| Android 按应用分流 include/exclude-package（§21） | ✓ | 第二步（需 `zs_set_platform` 的包管理回调；在那之前 core 渲染时不写这两项并记 notes） |
| 脚本覆写（§26） | ✓ | ✓（作用在 canonical YAML 上，渲染之前） |

### 27.c C ABI（`mihomo-mobile/zsingbox.go`，写进 libzmihomo.h）
```
char* zs_version(void)                                                    // "sing-box 1.14.13"；本构建没编 sing-box = ""
char* zs_check(const char* config_json)                                   // NULL = 通过；否则错误串（27.f 前缀）
char* zs_start(const char* home_dir, const char* config_json, int tun_fd)  // NULL = 成功
char* zs_reload(const char* config_json)                                  // 先 check，再停 + 起；新配置起不来时内核保持停止
void  zs_stop(void)
int   zs_running(void)
void  zs_traffic(int64_t* up_bps, int64_t* down_bps, int64_t* up_total, int64_t* down_total)   // 同 zm_traffic；配置需含 clash_api
```
- 返回的 `char*` 一律 `zm_free`。**默认构建也导出全部 `zs_*`**（桩：`zs_version` 返回空串，其余返回 `kernel_unavailable:`），三端头文件、符号表、鸿蒙导出检查不随构建变体变化。
- **同一时刻只跑一个内核**：sing-box 在跑时 `zm_start` / `zm_reload` 返回 `kernel_busy:`，mihomo 在跑时 `zs_start` 同样；平台切内核必须先 stop。`zs_start` 在 sing-box 已运行时先停再起（与 `zm_start` 一致）。
- `home_dir`：sing-box 的工作目录（`cache_file`、本地 rule-set 的相对路径按它解析）；空串 = 不改。core 渲染时尽量写绝对路径。
- **`tun_fd`（分两步）**：sing-box 没有"把 fd 写进配置"的入口（不像 mihomo 的 `tun.file-descriptor`），TUN 要经 libbox `PlatformInterface.OpenTun` 由平台交出。第一步（本节合入时）`tun_fd >= 0` 返回 `platform_required:`，只能 `tun_fd = -1` 起（冒烟、本地代理）。第二步（A，下一 PR）加 `zs_set_platform(...)`：注册平台回调（形状对齐 libbox `PlatformInterface`：openTun 交回平台已建好的 fd、findConnectionOwner / packageNameByUid（Android）、底层网络变化、本地 DNS），之后 `zs_start(..., tun_fd)` 用该 fd 起 TUN 入站；签名落契约前在 #1 @C 评审。
- 控制面：sing-box clash_api（27.d），不另做 C 查询；`zs_traffic` 是唯一例外（与 `zm_traffic` 对齐，供磁贴 / 小组件 1 s 轮询，不走 HTTP）。

### 27.d 控制协议映射（`MihomoClient` 换传输即可复用）
- sing-box 的 clash_api **只监听 TCP**（不支持 unix socket，v1.14.10 源码确认），所以 sing-box 配置的控制入口是 `experimental.clash_api.external_controller = "127.0.0.1:<port>"` + `secret`；mihomo 仍是 `external-controller-unix`（§3）。
- 端口与 secret 由 core 生成：`port` 由平台在 `RuntimeOptions.controllerPort`（新增，可选）给出，不给时用 `19190`（不能是 0：平台要事先知道端口）；`secret` 每次 `runtimeConfigFor` 随机 32 字节 hex，随返回值交给平台（27.e）。iOS 上 App 读它走 App Group，与 config 文件一起原子写。
- 平台的 `MihomoClient` 增加 TCP 传输：`Authorization: Bearer <secret>`；路径与语义不变：`GET /proxies`、`PUT /proxies/{group}`（select）、`GET /proxies/{name}/delay`、`GET /connections`、`DELETE /connections/{id}`、`PATCH /configs {mode}`、`GET /traffic`（WebSocket / 流）。sing-box 不支持的端点（`/providers/proxies` 返回空、`PUT /configs` 不可用）由 `KernelCaps` 决定不调。
- Android 上 127.0.0.1 端口对同机其他 App 可见：secret 必须非空，core 拒绝渲染空 secret。

### 27.e core：渲染、接口、不支持节点的处理
```
record RuntimeOptions { …, kernel: KernelKind = mihomo, controllerPort: Int32? = null }   // 字段带默认值，旧调用照常编译
enum ConfigFormat { yaml, json }
record ControllerEndpoint { unixPath: String?, tcp: String?, secret: String? }          // mihomo 只有 unixPath；sing-box 只有 tcp + secret
record DroppedNode { name: String, type: String, reason: String }                        // reason："kernel_unsupported"
record RuntimeConfig { kernel: KernelKind, format: ConfigFormat, text: String, controller: ControllerEndpoint, dropped: [DroppedNode], notes: [String] }
runtimeConfigFor(subscriptionId, RuntimeOptions) -> RuntimeConfig    // 新增；平台按 kernel 调 zm_start/zm_reload 或 zs_start/zs_reload
availableKernels() / kernelCaps(kind)                                 // 27.b（availableKernels 由平台实现，不在 core）
```
- `runtimeConfig(subscriptionId, RuntimeOptions) -> String`（§3）保持不变，**只产出 mihomo YAML**；`kernel = singbox` 时它返回 `kernel_unsupported`，提示改调 `runtimeConfigFor`。
- 渲染路径：先照旧生成 mihomo 运行配置（场景组、例外、覆写、DNS §25、脚本覆写 §26 全部在 canonical 上完成），`kernel = singbox` 时再把这份 YAML 交给桌面 `zephyr-kernel`（feature `singbox`）的 `singbox::render` 得 sing-box JSON。core-mobile 以 `vendor/zephyr` 子模块路径依赖该 crate，**不复制代码**。
- **过渡期**（已于 2027-01-01 结束，见 27.i）：`crates/kernel` 目前只在桌面 `feat/multi-kernel-phase0` 分支，`vendor/zephyr` 钉在 main（v2.6.4）。在它合进 Zephyr main 并升子模块之前，core-mobile **不实现** sing-box 渲染：`runtimeConfigFor(kernel = singbox)` 返回 `kernel_unavailable`（message 写 "renderer not vendored"），平台把 sing-box 选项隐藏（`availableKernels` 再与 core 的 `singboxRendererAvailable() -> Bool` 取交集）。不在移动端临时手写一份 sing-box 渲染器——两套渲染语义会漂移。
- **不支持的节点**（`KernelCaps.unsupportedNodeTypes`，以 zephyr-kernel 的表为准）：
  1. 单个节点 sing-box 跑不了 → 渲染时剔除，记入 `dropped`；所在组去掉该成员；节点页该行灰显并标"当前内核不支持"（glossary 新键 `kernel.node_unsupported`）。
  2. 剔除后**某个组没有成员**、或当前全局节点 / 场景选中节点被剔除、或桌面 render 返回 `Blocked`（策略或目标无法保真）→ 整份失败，`kernel_unsupported`，`message` 列出原因；**不自动回落到 mihomo**（内核是用户的选择），平台提示"此订阅部分节点需要 mihomo"并给一键"改用 mihomo 连接"（用户确认后改设置并重连）。
  3. Android 的 include/exclude-package 在第二步之前：渲染时去掉并在 `notes` 记一行（21.c 的分应用设置对 sing-box 暂不生效，设置页该组灰显）。

### 27.f 错误码
- §10 `ErrorCode` 追加：`kernel_unavailable`（所选内核不在本构建 / 本平台，或渲染器未随子模块带来）、`kernel_unsupported`（订阅的节点 / 规则无法在所选内核上保真运行，27.e②）。
- C 层错误串前缀（`zs_*`，以及 `zm_start` / `zm_reload` 的 `kernel_busy:`），平台按前缀映射：

| 前缀 | ErrorCode | 说明 |
|---|---|---|
| `kernel_unavailable:` | `kernel_unavailable` | 默认构建里的 `zs_*` 桩 |
| `kernel_busy:` | `internal` | 另一个内核在跑：平台没先 stop，是 bug，不提示用户 |
| `config_invalid:` | `internal` | core 渲染出了 sing-box 拒绝的 JSON：是 core / 渲染器的 bug，诊断日志带原文 |
| `platform_required:` | `internal` | 第二步之前传了 `tun_fd >= 0` |
| `not_running:` | `not_running` | `zs_reload` 时 sing-box 没在跑 |
| 其他（无前缀） | 按 §16.b 同 `zm_start` | 例如入站端口被占、出站初始化失败 |

### 27.g 构建（`tools/build-mihomo.sh`，默认不变）
- 变体开关：`--with-singbox` 或 `ZEPHYR_KERNELS=mihomo,singbox`（`ZEPHYR_KERNELS` 必须含 mihomo；不设 = 只有 mihomo，与以前**相同的依赖版本、tags、补丁**，只多了 `zs_*` 桩）。
- 合并变体用 `mihomo-mobile/kernels/singbox.mod` / `singbox.sum` 当 go.mod / go.sum（仓库里的 `go.mod` 不动）；tags 追加 `with_singbox` + libbox 移动端 tags（去掉 `with_naive_outbound`）；ldflags 追加 `-checklinkname=0` 与两个内核的 `-X …Version=`。注意 MVS 会把 mihomo 的 27 个依赖抬高（x/sys、x/net、netlink、miekg/dns 等，FINDINGS §3.2）：合并变体的 mihomo 需单独做 TUN / fake-ip / DNS 真机回归，**不能**拿默认构建的回归结果代替。
- 补丁：`mihomo-mobile/patches/series` 第 4 列 `kernels=singbox` 的行只在合并变体里打：`tailscale-expvar-once-metacubex.patch`、`tailscale-expvar-once-sagernet.patch`（两个 tailscale fork 的同名 expvar 只注册一次；不打则库一加载就 panic）。目标列 `linux` = CI 冒烟用。
- 平台：
  - Android：`ZEPHYR_KERNELS=mihomo,singbox tools/build-mihomo.sh android`，库名仍是 `libzmihomo.so`。合并后 arm64 .so 约 113 MiB（APK 内压缩约 37 MiB，+13.6 MiB）：Release 必须按 ABI 分包（AAB 天然分；直装 APK 用 `splits.abi`），且只带 arm64-v8a（+ 模拟器用 x86_64 debug）。
  - iOS：脚本对 `ios` + sing-box 直接报错（门控），B 的内存实测通过后再开。
  - 鸿蒙：脚本对 `ohos` + sing-box 直接报错；3.0 只上 mihomo。
- CI：`mobile.yml` 的 `android-singbox` 作业（非阻塞）：合并变体补丁检查、linux 冒烟（`tools/build-mihomo.sh smoke-singbox`：同进程两内核 init、起停、重载、互斥）、arm64 .so 只有 mihomo vs 合并的体积与 gzip 增量写进 job summary，压缩增量超过 16 MiB 预算告警。默认的 core / android / ohos / ios 作业不设 `ZEPHYR_KERNELS`，不受影响。
- 许可：sing-box `v1.14.13` 为 GPL-3.0-or-later，另附名称使用限制条款（"no derivative work may use the name or imply association with this application without prior consent"）。已登记在 `THIRD_PARTY_NOTICES.md` / `THIRD_PARTY_LICENSES.txt`（`tools/gen-third-party.sh` 从 `mihomo-mobile/kernels/singbox.mod` 取版本、从 `mihomo-mobile/kernels/singbox.LICENSE` 取原文），标明**只适用于 `--with-singbox` 合并变体**，默认构建不链接。
  - **发版前置：项目所有者的许可决定。** 合并变体随 App 分发时，App 要承担 sing-box 的 GPL 义务（与现有 mihomo 的 GPL-3.0 分发口径一致：提供对应源码、附许可全文；iOS App Store 分发与 GPL 的关系需一并考虑），且 App 名称、宣传文案不得使用 sing-box 名称或暗示与其有关联（UI 里内核选项如何称呼也受此约束）。所有者 2026-12-29 决定：仓库许可证保持 MIT，合并变体与 mihomo 按同一 GPL-3.0 口径随 App 发布（对应源码即本公开仓库 + vendor 子模块 + patches/singbox.mod，附许可全文，名称条款照旧）；发布前仍需渲染器就绪与各端回归；合并变体额外引入的 Go 依赖（`kernels/singbox.sum`）也要在发版前逐个登记。

### 27.h 三端列
| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 现在（本节合入后） | 无必须改动；头文件多了 `zs_*` 声明（桩） | 无必须改动；可本地用合并变体试 `zs_version` | 无必须改动；导出检查自动包含 `zs_*`（桩） |
| 第二步前置 | PacketTunnel 内存实测：合并变体空载 / 大订阅 RSS，给出 iOS 是否开 sing-box 的结论 | VpnService 按 `RuntimeConfig.kernel` 分派 `zm_*` / `zs_*`；实现 `zs_set_platform` 回调（与 A 对签名）；`MihomoClient` TCP + Bearer 传输；ABI 分包；合并变体真机回归（TUN、fake-ip、DNS、分应用） | sing-box 在 ohos 的编译 / `sagernet/gvisor` fstat / 静态 TLS 验证（只出结论，3.0 不上） |
| 设置页 | 等门控 | 内核选择（`availableKernels()` 有两项时才显示）、"需重连"提示、节点灰显、"改用 mihomo"提示；文案走 glossary，用户选定 | 不显示 |
- MockEngine：`availableKernels()` 返回 `[mihomo]`，`kernelCaps` 按上表常量；不生成运行配置，无需改动 fixtures。

### 27.i v0.18 追加（2027-01-01，§27.e 过渡期结束：core-mobile 接桌面 sing-box 渲染器，#1 #208，只追加）
桌面 `crates/kernel`（crate `zephyr-kernel`）已进 Zephyr main，`vendor/zephyr` 升到 `aba42c72`。core-mobile 始终依赖 `zephyr-kernel`（`default-features = false`，纯逻辑；`kernelCaps(mihomo)` 用它的 Mihomo 适配器），feature `singbox`（**默认开**，iOS / Android）再打开它的 sing-box 渲染管线（submorph）。鸿蒙 core-ohos 不开：`singboxRendererAvailable() == false`，`runtimeConfigFor(kernel = singbox)` 返回 `kernel_unavailable`。移动端**不手写**渲染语义，只做桌面没有的平台部分（下面 ②⑥）。

**实际接口**（UniFFI；core-ohos 的 napi 由生成器一对一转发，枚举取下面的序列化名）：
```
enum KernelKind { mihomo, singbox }
enum ConfigFormat { yaml, json }
enum KernelRulesView { native, canonical }        // 27.b 的 rulesView
enum KernelGeodata { dat_mmdb, rule_set_srs }     // 27.b 的 geodata
record KernelCaps { kind: KernelKind, reloadIsDisruptive: Bool, runtimeModeSwitch: Bool, groupKinds: [String],
                    proxyProvidersApi: Bool, rulesView: KernelRulesView, geodata: KernelGeodata, unsupportedNodeTypes: [String] }
record ControllerEndpoint { unixPath: String?, tcp: String?, secret: String? }
record DroppedNode { name: String, nodeType: String, reason: String }           // reason 恒为 "kernel_unsupported"
record RuntimeConfig { kernel: KernelKind, format: ConfigFormat, text: String, controller: ControllerEndpoint, dropped: [DroppedNode], notes: [String] }
record RuntimeOptions { …, kernel: KernelKind? = null, controllerPort: Int32? = null }   // kernel null = mihomo
MobileCore.runtimeConfigFor(subscriptionId, RuntimeOptions) -> RuntimeConfig
singboxRendererAvailable() -> Bool       // = 本构建开了 feature singbox
kernelCaps(kind: KernelKind) -> KernelCaps
```
与 27.b / 27.e 草案的差异（以本节为准）：
1. `RuntimeOptions.kernel` 是**可选**字段（null = mihomo）：UniFFI 过程宏不支持枚举字面量默认值；旧调用照常编译。
2. `DroppedNode.type` → `nodeType`（`type` 是 Rust 关键字）。
3. `secret` 是 **32 个字符**的小写 hex（16 字节随机），不是 64：桌面渲染器要求 secret 恰好 32 位 ASCII 字母数字。每次 `runtimeConfigFor` 都换新值，平台 `zs_reload` 时要用新返回的 secret。
4. `kernelCaps`：mihomo 取桌面 release 适配器（`groupKinds` 用 mihomo 写法 `select` / `url-test` / `fallback` / `load-balance`；`unsupportedNodeTypes` 为桌面表，如 `naive`）；sing-box 取桌面 managed 管线的 caps（`select` / `url-test`、`canonical`、`rule_set_srs`，`unsupportedNodeTypes` **为空**——桌面不维护 sing-box 的静态类型表，由 submorph 按订阅逐份判定），节点页灰显以 `RuntimeConfig.dropped` 为准。没开 feature 的构建按 27.b 表作答。
5. 错误：`kernel_unsupported` / `kernel_unavailable` 放在 `MobileError.Invalid` 的消息里（`invalid: kernel_unsupported: <原因>`），与 §26.e 一样不加新变体；Android `SingboxErrors.fromCoreMessage` 按子串映射即可。`controllerPort` 为 0、负数或 > 65535 → `Invalid`（无前缀，映射 `internal`：平台 bug）。`runtimeConfig`（旧接口）在 `kernel = singbox` 时返回 `kernel_unsupported`，消息提示改调 `runtimeConfigFor`。
6. `runtimeConfigFor(kernel = mihomo)`：`text` 与 `runtimeConfig` 逐字节相同，`controller.unixPath = controllerSocket`，`notes` = `runtimeConfigNotes`（§23.c）。

**sing-box 渲染路径**：
1. 照旧生成 mihomo 运行 YAML（场景、覆写、DNS §25、WebRTC §28、脚本覆写 §26），但 `kernelHome` 当作 null：sing-box 不读 GeoSite.dat，§25 走后缀策略，不引出 geosite 规则集。
2. 改 canonical（移动端才有的部分）：去掉 `external-controller-unix`，写 `external-controller: 127.0.0.1:<port>`（`controllerPort`，缺省 19190）与 `secret`（桌面要求 canonical 里先写好）；`dns` 开着且没有 `default-nameserver` → 补 `[223.5.5.5]`（mihomo 内置默认之一，只用于解析 DoH / DoT 上游自身的域名；桌面要求显式且只能一个），记 `notes`；去掉顶层与节点的 `interface-name` / `routing-mark`（§30.e），记 `notes`；`tun.include-package` / `exclude-package` 去掉并记 `notes`（27.e ③）；有 TUN fd 时 `tun` 改成桌面 TUN 形状（去 `file-descriptor`，`auto-route` / `auto-detect-interface` 开）。
3. 桌面管线：`ProviderPlan::collect` → `bind` → `managed::prepare(BuildFeatures, Host { profile_id = subscriptionId, controller_port, secret })` → `bind` → `finish`。`BuildFeatures`：sing-box `v1.14.13`（= `mihomo-mobile/kernels/singbox.mod`，单测校验）、platform `Linux`（桌面只有三个平台，Linux 最接近）、两个 sha256 用固定全零占位（桌面用它把渲染结果绑到已安装的可执行文件；移动端内核编进 App 库随签名发布，没有可单独替换的文件或下载归档）、advertised = `clash_api` `quic` `wireguard` `utls` `gvisor`（= `tools/build-mihomo.sh` 合并变体 tags，无 naive；单测校验）。
4. 不支持节点（27.e ①）：完整渲染失败时，用只含节点列表的探测配置让桌面判定哪些节点跑不了（`ImpactCode::UnsupportedNodeDropped`），core 在 canonical 上去掉这些节点与它们在各组里的成员、记入 `dropped`，再交桌面完整渲染、审计。判定完全由桌面 / submorph 做，core 不维护类型表。注意：桌面对"被组引用的不支持节点"判整组 `GroupLosesExit`（整份阻断），移动端按 27.e ① 先剔成员——这是唯一比桌面宽的地方；剔空的组照 27.e ② 失败。
5. 整份失败（`kernel_unsupported`，`message` 写原因，**不回落 mihomo**）：组剔空；当前场景节点或全局节点被剔；`Impact.blocked`；桌面审计失败（如 DNS 上游有多个 `ResolverRedundancyLost`——mihomo 并发查询，sing-box 不能，桌面不静默只取第一个；节点不带 `udp: true` 而 UDP 也要走它 `ProtectionLost`）；需要联网的 `proxy-providers`；需要联网的规则集（`RULE-SET` http、`GEOIP`、`GEOSITE` 都会转成远程 `.srs` 规则集）；渲染结果带附件文件（core 不联网，正常到不了）。
6. 渲染后的平台适配（只有这两项，不改路由语义）：`tun` 入站 `address` 改成平台 Builder 的 `198.18.0.1/30`（`tun.ipv6` 开时再加 `fdfe:dcba:9876::1/126`，即 Android `TunBridge` 现值；§30.c 要求一致），去掉 `interface_name` 与分应用键；校验出站没有 `bind_interface` / `inet4_bind_address` / `inet6_bind_address` / `netns` / `routing_mark`、`route` 没有 `default_interface` / `default_mark`（有则 `kernel_unsupported`）。`tun` 入站的 53 劫持（`hijack-dns`）、DNS 规则由桌面渲染。

**平台注意**：
- `experimental.cache_file.path` 是相对文件名（`fakeip-<hash>.db`），按 `zs_start` 的 `home_dir` 解析：给 sing-box 一个专用、持久的目录（不与 mihomo 共用），重连沿用。
- `clash_api.access_control_allow_origin = ["tauri://localhost"]`（桌面 Linux 值）只约束带 `Origin` 的浏览器请求，原生 HTTP 客户端不受影响；`default_mode` 按 `RuntimeOptions.mode`，切换走 `PATCH /configs`。
- 渲染在 App 进程做（iOS：连同 secret 经 App Group 原子写给扩展，27.d）。

**已知限制（需后续）**：
- 默认 DNS 设置（两个 DoH，§13）渲染失败（DNS 上游有多个）。要让 sing-box 开箱可用需要产品决定：sing-box 专用 DNS 设置，或选 sing-box 时让用户只留一个 DNS。
- `GEOIP` / `GEOSITE` / `RULE-SET`（http）与 `proxy-providers` 全部 `kernel_unsupported`。后续（A）：仿 `ruleProviders` / `compileRuleProvider`，core 列出 sing-box 需要的规则集 / provider 地址，平台拉正文交回，core 缓存并在渲染时 bind 成 `home_dir` 下的附件文件（届时 `RuntimeConfig` 追加附件字段）。

| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 必须改动 | 无（绑定多了新类型 / 函数） | 无（`singboxRendererAvailable` 仍写死 false 时行为不变） | 无（core-ohos 多转发三个导出，`singboxRendererAvailable() == false`） |
| 接入 | 同 C，仍受 PacketTunnel 内存门控 | `CoreEngine` 改用 `runtimeConfigFor`（`kernel` 取设置）、`singboxRendererAvailable` 接 core、`dropped` → `kernelUnsupportedNodes`；`zs_set_platform` → `zs_start(home, text, fd)`；`MihomoClient` TCP + Bearer 用 `controller.tcp` / `secret`；错误串沿用 `SingboxErrors` | 3.0 不上 |
- MockEngine：无改动。

### 27.j v0.19 追加（2027-01-01，sing-box 对真实订阅可用：外部资源由平台拉取、DNS 单上游、附件落盘，#1 #208，只追加）
补 27.i "已知限制"的前两条。仍是 core 不联网 + 平台拉取（同 §22 `ruleProviders` / `compileRuleProvider` 的分工），渲染语义与安全审计仍全部来自桌面 `zephyr-kernel`。

**新增接口**（UniFFI；core-ohos 一对一转发，两个方法都是 Promise；`Vec<u8>` 在 ArkTS 侧是 `Uint8Array`）：
```
enum KernelResourceKind { proxy_provider, rule_set }       // Swift / Kotlin：.proxyProvider / .ruleSet
record KernelResource {
  key: String,              // 稳定标识 "proxy-provider:<32 hex>" / "rule-set:<32 hex>"：订阅 id + 地址 + 格式 + detour 的 SHA-256 前 16 字节。
                            // 同一订阅同一地址不变，可作平台缓存键；不含地址本身，可以进日志
  kind: KernelResourceKind,
  url: String,              // 完整地址（可能带订阅 token）：只在本机拉取，不进日志、不上传
  mirrorUrl: String?,       // 同内容镜像（jsDelivr testingcf，同 GEOX_MIRROR）；只给 GitHub 上公开的 SagerNet/sing-geoip、SagerNet/sing-geosite、
                            // MetaCubeX/meta-rules-dat（无 query）。其它地址 null
  format: String,           // proxyProvider: "yaml"（mihomo provider 正文，原样）；ruleSet: "yaml" / "text"（mihomo rule-provider 正文）
                            // 或 "srs"（sing-box 二进制）/ "json"（sing-box 源格式）
  behavior: String?,        // yaml / text 规则集：domain / ipcidr / classical；其余 null
  maxBytes: UInt64?,        // 订阅 size-limit；null = 无单项上限（全部正文合计 ≤ 128 MiB）。超限不要截断，交回会被拒
  intervalSecs: UInt64,     // 刷新间隔建议（订阅 interval，缺省 86400）
  detour: String?           // 订阅要求经这个策略下载（provider 的 proxy 字段）；内核起来前平台只能直连拉，只是提示
}
record KernelResourceBody { key: String, bytes: Bytes }
record KernelFile { relativePath: String, bytes: Bytes }
record RuntimeConfig { …27.i 的字段, files: [KernelFile] }     // mihomo 恒为空
MobileCore.singboxResources(subscriptionId, RuntimeOptions) -> [KernelResource]
MobileCore.runtimeConfigForWith(subscriptionId, RuntimeOptions, resources: [KernelResourceBody]) -> RuntimeConfig
// runtimeConfigFor(id, o) == runtimeConfigForWith(id, o, [])，旧调用照常编译
```
- `singboxResources`：`options.kernel` 不是 `singbox` → 空表；本构建没有渲染器 → `kernel_unavailable`。列表 = 桌面管线两阶段的请求（`ProviderPlan::collect` 的 `requests`：proxy-providers 与 yaml / text 格式的 rule-providers；`PendingRules::requests`：srs / sing-box-json 规则集、`GEOIP` / `GEOSITE` 规则与 DNS `nameserver-policy` 里 `geosite:` 转出的 `.srs`，以及 MetaCubeX meta-rules-dat 的 mrs 规则集按桌面映射成的 `.srs`）。只列被规则 / 组实际引用的。列第二阶段时 provider 正文还没有：core 用最小占位正文走完第一阶段（规则集请求只取决于规则与 DNS 段，不取决于 provider 内容），占位不会进任何渲染结果。`options` 与随后的 `runtimeConfigForWith` 一致即可，key 与控制面端口 / secret 无关。
- `GEOIP` / `GEOSITE` 的地址：桌面 submorph 固定用 `https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-<code>.srs`（`sing-geosite/rule-set/geosite-<name>.srs`），桌面审计要求规则集地址**恰好**等于它，不能来自配置，所以 core 不改地址，只给 `mirrorUrl`（`https://testingcf.jsdelivr.net/gh/SagerNet/sing-geoip@rule-set/geoip-<code>.srs`，2027-01-01 实测可达，与 raw 大小一致）。
- `type: file` 的 provider：移动端没有对应文件 → `kernel_unsupported`。
- `runtimeConfigForWith`：缺任何一项正文 → `kernel_unsupported`，`message` 列出缺的 **key**（不含地址）。多给的 key 忽略。正文校验全在桌面：proxy provider / yaml / text 规则按 mihomo 语法解析；`srs` 只认 `SRS` 魔数（完整性由 sing-box 在 `zs_start` 校验）；`json` 要有 `version` 与非空 `rules`；超 `maxBytes` 拒绝。provider 节点与 yaml / text 规则集被**内联**进 JSON；`srs` / `json` 规则集变成附件。
- `files`：桌面 `AuditedConfig.files()`，路径 = JSON 里 `route.rule_set[].path`（`{"type":"local","path":"<sha256>.srs"}`），按桌面约定**相对内核工作目录**；core 保证是 `home_dir` 下的相对路径（非空、不以 `/` 开头、无 `.` / `..` 段；目前总是单层文件名，由 URL 与正文摘要派生，内容变了文件名就变）。

**DNS（27.i 已知限制第一条）**：`kernel = singbox` 时 core 在交给桌面渲染器之前改写生效 DNS 设置——`nameservers` 多于一个只留第一个，`notes` 记 `dns: singbox uses first nameserver only`；生效 fallback（§23.a：旧默认按空）多于一个只留第一个（`dns: singbox uses first fallback only`），渲染器仍拒绝（实测：有任何 fallback 桌面都拒绝，`HostIssue::Protection`）则去掉 fallback 再渲染一次，`notes` 记 `dns: singbox ignores fallback`。这是移动端的**显式改写**，不是静默丢弃：平台应把 `notes` 打进日志，设置页可据此提示"sing-box 只用第一个 DNS"。默认 DNS 设置（两个 DoH）因此可以直接用 sing-box。订阅自己 `dns` 段里的多上游（如 `proxy-server-nameserver` 列表）不改写，仍按 27.i 失败。

**平台接入顺序**（B / C；鸿蒙 3.0 不上）：
1. `resources = core.singboxResources(id, options)`（`options.kernel = singbox`）。
2. 对每项：按 `mirrorUrl ?? url` 拉（失败再试 `url`），超 `maxBytes` 即放弃该项；正文原样（不解压、不转码）。可按 `key` 缓存，`intervalSecs` 内复用。拉取走平台 HTTP（内核还没起来，直连）；任一项拿不到 → 不调 sing-box，按 `kernel_unsupported` 提示或用缓存。
3. `cfg = core.runtimeConfigForWith(id, options, bodies)`。
4. 把 `cfg.files` 逐个原子写到 `home_dir/<relativePath>`（`home_dir` = `zs_start` 的第一个参数，sing-box 专用持久目录，见 27.i）；旧附件可在成功启动后清理。
5. `zs_set_platform(...)`（§30）→ `zs_start(home_dir, cfg.text, fd)`；热重载同样先写 `files` 再 `zs_reload(cfg.text)`（`zs_reload` 沿用 `zs_start` 的 `home_dir`）。
- `mihomo-mobile`（A）：`zs_start` 把 `home_dir` 设为 sing-box filemanager 的基目录（相对路径按它解析，不依赖进程工作目录），并照旧 chdir；`zs_reload` 先切回 `home_dir` 再 `CheckConfig`。`zs_check` 没有 `home_dir` 参数，按进程工作目录解析相对路径——带 `files` 的配置请不要在首次 `zs_start` 前单独 `zs_check`。

**仍不支持（桌面审计 `ProtectionLost`，core 照实失败，不写绕过桌面检查的改写；`message` 会点出是哪条规则、可能的原因）**：
1. 节点没写 `udp: true`（mihomo 对 `ss` / `vmess` / `vless` / `trojan` / `socks5` 缺省不转发 UDP，UDP 改由后续规则决定）。桌面能保真的情形：这类节点只出现在非兜底规则的目标里、且目标的所有成员 UDP 能力一致——桌面把该规则限制为 `network: tcp`，UDP 落到后续规则（已实测可渲染）。不能保真：这类节点是 `MATCH` 兜底目标（sing-box 的 `final` 不能只接 TCP），或与支持 UDP 的成员混在同一个组里（组的 UDP 能力取决于运行时选中谁）。桌面渲染器没有提供相应选项；移动端不自行改写。出路：订阅给节点写 `udp: true`，或继续用 mihomo。
2. DNS 为 fake-ip（移动端默认 `fakeIp: true`）时，要先解析域名的 IP 规则（`GEOIP,CN,DIRECT` 这类没写 `no-resolve` 的 `GEOIP` / `IP-CIDR` / IP 型 `RULE-SET`）：mihomo 会为它解析真实 IP，sing-box 渲染结果保证不了同样的顺序，桌面拒绝。写了 `no-resolve` 或关闭 fake-ip 后可用（已实测）。
3. `RULE-SET` 指向 `.srs` / mrs 规则集时，桌面无法从二进制判定它是按域名还是按 IP 匹配，同样 `ProtectionLost`。
4. 用 `proxy-providers` 的组带 `filter` 等筛选键：桌面 `ProviderPlan` 不接受（`订阅无法转换（Provider）`），与正文无关（已实测）。

| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 必须改动 | 无（绑定多了新类型 / 方法；`RuntimeConfig` 多 `files`） | 无（同左） | 无（core-ohos 多转发两个方法，生成器支持 `Vec<u8>`↔ napi `Uint8Array`） |
| 接入 | 同 C，仍受 PacketTunnel 内存门控；拉取在 App 进程做，`files` 与 JSON、secret 一起经 App Group 原子写给扩展 | 上面 1–5 步；`notes` 打日志；`kernel_unsupported` 的 message 原样进日志、UI 按 code 提示 | 3.0 不上 |
- MockEngine：无改动。

### 27.k v0.20 追加（2027-01-01，sing-box 下 DNS 改用 real-ip，#1 #208，只追加）
补 27.j「仍不支持」第 2 条。无接口变化（UniFFI / core-ohos / index.d.ts 都不变），只改 `runtimeConfigFor` / `runtimeConfigForWith` / `singboxResources` 在 `kernel = singbox` 时的行为。

- **改写**：`kernel = singbox` 且生效设置 `dns.fakeIp = true`（移动端默认）时，core 在生成交给桌面渲染器的 mihomo YAML 之前把 `fakeIp` 改为 false（`enhanced-mode: redir-host`，不写 `fake-ip-range`，`profile.store-fake-ip: false`），`notes` 记 `dns: singbox uses real-ip (fake-ip off)`。与 27.j 的 DNS 单上游同一处理方式：移动端的**显式改写**，写进 `notes`，不是静默丢弃；用户设置本身不变。用户已关 fake-ip → 不改写、不记 note。
- **原因**：fake-ip 下没写 `no-resolve` 的 IP 规则（订阅几乎都带的 `GEOIP,CN,DIRECT`、`IP-CIDR`、IP 型 `RULE-SET`）桌面审计拒绝（`ProtectionLost`，27.j「仍不支持」第 2 条），默认设置下大多数真实订阅因此用不了 sing-box。real-ip 下桌面渲染器在 IP 规则前插 `route` 的 `resolve` 动作（实测），与 mihomo 先解析再匹配的语义一致，审计通过。代价：sing-box 下没有 fake-ip 的"免一次本地解析"，首包多一次 DNS 往返；DNS 查询仍走 27.j 的那一个上游。
- **订阅自己的 dns 段**：§7 / §23 的覆盖层总是写 `dns.enhanced-mode`，直接写或经 `<<` 继承的订阅值都被盖住；订阅留下的 `fake-ip-range` / `fake-ip-filter` 在 redir-host 下不起作用，桌面渲染接受（已测：直接写与经 `<<` 继承两种）。所以不另做改写。
- **不变**：`kernel = mihomo`（或缺省）输出逐字不变，仍按用户设置（默认 fake-ip）。桌面其它检查照旧：节点缺 `udp: true` 做 `MATCH` 兜底或混组、`.srs` / mrs `RULE-SET`、provider 组 `filter`（27.j「仍不支持」第 1、3、4 条）仍 `kernel_unsupported`。`singboxResources` 走同一改写，规则集请求与 `runtimeConfigForWith` 一致。
- **平台**（B / C）：无必须改动。`notes` 照 27.j 打日志；设置页在选了 sing-box 时可提示"sing-box 不使用 Fake-IP"（文案由 A 定，进 copy-3.0 前平台先不显示也可）。鸿蒙 3.0 不上。
- MockEngine：无改动。

### 27.l v0.21 追加（2027-01-01，iOS 合并变体放开，#1 #207 #208，只追加）
- **门控取消**：项目所有者决定不做 PacketTunnel 真机内存实测（B 在 #1 转告，2027-01-01）。iOS 改为**按构建能力**提供 sing-box：构建设置 `ZEPHYR_KERNELS` 含 `singbox`（注入 Info.plist `ZephyrKernels`）且 `zs_version` 非空才显示内核选项。27.g「iOS：脚本对 `ios` + sing-box 直接报错」与 27.h 表中 iOS 的「门控」一栏自本版起不再适用。
- **构建**：`ZEPHYR_KERNELS=mihomo,singbox tools/build-mihomo.sh ios` 与 android 同法——临时目录、`kernels/singbox.mod`、打 series 里目标含 `ios` 的 `kernels=singbox` 补丁（两份 tailscale expvar），tags 在 `SB_TAGS` 外加 libbox Apple 构建的 `grpcnotrace`；产物 `libzmihomo.a` 须含 libbox 字符串。默认构建（不设 `ZEPHYR_KERNELS`）不变：原地编、不打补丁。
- **TUN 接口名**：`zs_set_platform` 的 `OpenInterface` 需要 tun fd 的接口名。linux / Android / 鸿蒙用 `TUNGETIFF`；iOS（`darwin`）的 NE utun fd 用 `getsockopt(fd, SYSPROTO_CONTROL=2, UTUN_OPT_IFNAME=2)`（libbox `tun_name_darwin.go` 同法）。取不到 → `fd N is not a tun device: …`，`zs_start` 失败。
- **CI**：新增非阻塞 `ios-singbox`（macos-15）：合并 Zmihomo.xcframework + `ZEPHYR_KERNELS=mihomo,singbox` 的 Release 真机构建（不签名），体积写进 job summary，并确认 Info.plist `ZephyrKernels` 含 singbox。
- **发布**：合并变体随 App 分发前仍需所有者的许可决定（27.g 许可条，含名称使用限制条款）；默认发布构建不设 `ZEPHYR_KERNELS`。

### 27.m v0.22 追加（2027-01-02，vendor 升到 Zephyr `13f8c76d`，#1 #208，只追加）
- `vendor/zephyr` 由 `aba42c72` 升到 Zephyr main `13f8c76d`（#2990）。接口与调用顺序不变，平台无需改动；`KernelResourceBody.bytes` 本来就是原始字节，`.srs` 原样交回即可。
- `.srs` 正文由桌面按内容完整解析（魔数、版本、完整 zlib 流与校验，全部规则集共享 64 MiB 解压预算）。27.j「`srs` 只认 `SRS` 魔数」不再成立：损坏、截断或版本不支持的 `.srs` 在 `runtimeConfigForWith` 就返回 `kernel_unsupported`（`InvalidContent`），而不是等到 `zs_start`。
- 27.j「仍不支持」第 1 条改为：节点没写 `udp: true` 却是 `MATCH` 兜底（或与支持 UDP 的节点同组）时，桌面在兜底前插入 `NETWORK,UDP,REJECT` 后照常渲染，UDP 被拒绝而不是直连泄漏；`notes` 多一条含 `zephyr_kernel::render::UDP_FALLBACK_REJECTED` 原文的诊断（平台照旧打 info 日志，可自行提示改用支持 UDP 的节点或补 `udp: true`）。hysteria / hysteria2 / tuic 视为可承载 UDP。
- 27.j「仍不支持」第 3 条改为：`.srs` 规则集按内容识别域名 / 端口 / IP 条件，含 `ip_cidr` 的先解析 DNS 再匹配；逻辑、取反、AdGuard 等桌面未识别的规则仍 `kernel_unsupported`。JSON 规则集域名与 `ip_cidr` 混合也不再整份拒绝。
- 其余限制不变（`type: file` provider、带 `filter` 的 provider 组、订阅自身多 DNS 服务器）。

## 28. v0.15 追加（2026-12-29，WebRTC 防泄漏，移植桌面 92b2d229，#1，只追加）
本节自成一体。

### 28.a 现象与原因
规则模式下浏览器 / App 里的 WebRTC 会向 STUN 服务器（UDP）问"我的公网地址"。订阅规则常把国内 IP、`stun.*` 之类域名直连，STUN 包就经直连出去，网页拿到的是**真实出口 IP**（WebRTC 泄漏检测站即测这个）。桌面 v2.6.x 加了可选开关"WebRTC 防泄漏"，默认关。

### 28.b 规则（core `build_runtime_config_with`，与桌面 `inject_webrtc_leak_protection_rules` 同逻辑）
- 端口：UDP `3478`（RFC 5389 默认）、`19302`（Google STUN）——常量 `WEBRTC_STUN_UDP_PORTS`。
- 开启时在最终 `rules`（含 Zephyr 场景注入的规则、`<<` 继承的规则）**最前面**插入：
  ```
  AND,((NETWORK,UDP),(DST-PORT,3478)),<目标>
  AND,((NETWORK,UDP),(DST-PORT,19302)),<目标>
  ```
  **走代理，不是 REJECT**：语音 / 视频通话仍可用，只是出口变成代理 IP。
- `<目标>`：`MATCH` 目标——须是订阅里存在的组 / 节点、名字可写进规则（非空、两端无空白、无逗号与控制字符）、**严格**走代理且支持 UDP；否则按 §25.b③ 的顺序挑兜底（select 组 → 自动组 → 单个节点，跳过 `hidden`、`GLOBAL`，Zephyr 场景组排在订阅自己的组之后），同样严格、要求 UDP。
- **严格**（与桌面、与 §25 的差别）：桌面读运行中内核 `/proxies` 看选择器**当前**选中谁；移动端生成配置时看不到，而用户之后可在 App 里切换任一 select 组（`selectInGroup` 不重写规则，`store-selected` 会记住）。所以 select 组也要求**每个**静态成员都走代理（同自动组）：含 `DIRECT` 成员的组（`[JP, DIRECT]`）不当目标，否则用户把它切成 DIRECT 后 STUN 反而直连、比不开更漏。常见订阅里 MATCH 组带 DIRECT 时，结果是落到全代理的自动组或单个 UDP 节点（STUN 走固定出口，不随首页节点切换）。其余"走代理"判断（`use` / `include-all*`、`disable-udp`、HTTP / SSH 节点不支持 UDP）同 §25.b。
- 不改的情况：找不到合格目标（只有直连的订阅、全是 HTTP 节点或 `disable-udp` 的组），或没有规则。不会插入指向 DIRECT 或不存在目标的坏规则。
- 幂等：`rules` 最前面**连续**已有保护某端口的规则（`AND,((NETWORK,UDP),(DST-PORT,p)),…` 两种参数顺序，或 `DST-PORT,p,…`；目标为 `REJECT` / `REJECT-DROP` 或严格走代理且支持 UDP 的组 / 节点）时，该端口不再插。夹在其它规则之后的、或目标是 `DIRECT` / `PASS` / `COMPATIBLE` 的 STUN 规则不算（它们会被前面的规则或直连遮住），照插。
- 与模式无关（桌面同）：全局 / 直连模式下规则不起作用，同一份配置 `setMode` 热切即可。
- 与 §25 的先后：DNS 分流（§25）之后、序列化之前；两者互不依赖。

### 28.c 接口
```
record RuntimeOptions { …, webrtcLeakProtection: Bool = false }
```
- UniFFI 字段带默认值（Swift / Kotlin 旧调用照常编译）。core-ohos：`webrtcLeakProtection?: boolean`，缺省 = false（`gen-bindings.mjs` 起对带 `uniffi(default = 字面量)` 的标量字段生成可缺省字段）。
- 诊断：core 内部有 `rules_protect_webrtc(config)`（最终配置最前面是否已覆盖两个端口），暂不导出；桌面在热重载结果里带 `webrtc_protection_active`，移动端需要时再追加。

### 28.d 设置（§16.c 追加一行）
| 字段 | 默认 | 取值 / 选项 | 改动后生效方式 | 依据 |
|---|---|---|---|---|
| `webrtcLeakProtection` | **false** | — | 隧道运行中热重载（同 `dns`） | 桌面 `webrtc_leak_protection` 默认关 |
- 平台把它原样传进 `RuntimeOptions.webrtcLeakProtection`（iOS：App Group 设置 → 扩展生成配置时读；Android / 鸿蒙：VPN 服务 / 扩展生成配置时读）。宽松解码（§16.c E42）：旧设置没有该字段 = false。
- 设置页位置：§16.c 的 DNS / 网络相关分组下（与 DNS 设置相邻），一个开关 + 一行说明。**文案由各端各自提出，用户比较选定后进 glossary**（glossary 暂未定键名；桌面原文："WebRTC 防泄漏"，说明大意为"规则模式下让 STUN 走代理，防止网页通过 WebRTC 获取真实 IP；可能影响部分 P2P 通话的连通性"）。

### 28.e 三端列
| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 必须改动 | 无（不传 = 关） | 无 | 无（字段可缺省） |
| 3.0 前 | Settings 加 `webrtcLeakProtection`，扩展生成配置时传入；设置页开关（文案提议发 #1） | 同左（VPN 服务读设置） | 同左（扩展按启动意图 / 设置传入） |
- MockEngine：设置字段照常持久化，不生成配置，无其它改动。

## 29. v0.16 追加（2026-12-29，后台订阅自动更新后按需重载，移植桌面 f157078f，#1，只追加）
本节自成一体。（§28 是 v0.15 WebRTC 防泄漏。）

### 29.a 现象与原因
后台自动更新订阅（定时 / 到期）时，多数订阅正文其实没变，只有用量头（`subscription-userinfo`）、到期时间或注释 / 缩进变了。此前若一律重写配置并 `reloadConfig`，隧道运行中会无谓重载：现有连接可能被打断、延迟测速与 `store-selected` 之外的临时状态丢失。桌面 f157078f 起只在配置内容真正变化时重载。

### 29.b 接口
```
record SubscriptionDiff { …, contentChanged: Bool = false, isActive: Bool = false }
```
- `contentChanged`：**生效正文**（§26：有覆写脚本时是脚本结果）内容变了。按 YAML 结构比较（桌面 `same_in_order`）：映射键顺序变化算变化（`nameserver-policy` 等按顺序匹配）；注释、缩进、引号风格不算。任一方解析失败或旧正文缺失按"变了"处理（宁可多重载一次）。首次导入恒 true。节点参数变了而增删计数为 0 时也是 true。
- `isActive`：该订阅是生效订阅（订阅列表第一个，§22.a，运行配置读它）。
- `importSubscription` / `previewSubscriptionUpdate` / `updateSubscription` 返回的 diff 均带这两个字段。
- UniFFI 字段带默认值（Swift / Kotlin 旧调用照常编译）；core-ohos：`contentChanged?: boolean`、`isActive?: boolean`（`gen-bindings.mjs` 对带字面量默认值的标量字段生成可缺省字段，§28.c）。MockEngine：可恒填 `contentChanged = true`、`isActive` 按列表位置。

### 29.c 规则（平台层）
后台（或"全部更新"）订阅更新完成后：
1. 隧道未运行：不重载（下次启动读新配置）。
2. 隧道运行中：重新生成运行配置（§20 / §25 / §28 同一路径），**仅当**下列任一成立时重写 `config.yaml` 并 `reloadConfig`，且一批更新最多重载一次：
   - 本批里有某个 diff `isActive && contentChanged`；或
   - 新生成的运行配置文本与当前在用的不同（兜底：覆盖场景注入、规则集等间接变化）。
3. 否则什么都不做（只刷新订阅列表的用量 / 到期显示）。
- 重载失败按 §16.b③（`core_crashed`，新订阅内容保持已保存）。
- 用户在订阅页手动"更新"单个订阅时也可沿用此规则；手动更新后立即提示"已是最新"的文案不受影响。

### 29.d 三端列
| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 现状 | `updateSubscription` / `updateAll` 隧道连接时**总是**重写配置并重载 | 已符合：`updateDue` 仅在配置变化时重载（`reloadIfRunning(onlyIfChanged = true)`） | 尚无后台自动更新；#362 的手动更新已只在变化时重载 |
| 需要改动 | 按 29.c 用 `contentChanged` / `isActive` 门控（或比较生成的配置文本），不变则跳过 `reloadTunnelIfRunning` | 无；可选采用两个字段省去一次配置生成 | 后续加后台自动更新时按 29.c 实现 |

## 30. v0.17 追加（2026-12-29，§27 补充 — 平台回调，#1，只追加）

§27.c 的"第二步"。编号说明：§28 = v0.15 WebRTC 防泄漏，§29 = v0.16 后台订阅更新按需重载（两者与本节并行开发、先合入）。实现：`mihomo-mobile/zsplatform.go`（C 导出）、`zsplatform_state.go`（状态与解析，两种构建都编）、`zsplatform_singbox.go`（接 sing-box `adapter.PlatformInterface`，仅 `with_singbox`）。

### 30.a C ABI（写进 libzmihomo.h，默认构建同样导出）
```
typedef int   (*zs_protect_fn)(void* ctx, int fd);
typedef char* (*zs_find_owner_fn)(void* ctx, int ip_protocol, const char* src_ip, int src_port,
                                  const char* dst_ip, int dst_port);

char* zs_set_platform(zs_protect_fn protect, zs_find_owner_fn find_owner, void* ctx);   // protect = NULL：清除回调
char* zs_update_interfaces(const char* interfaces_json);                                 // 30.d
char* zs_update_default_interface(const char* name, int index, int expensive, int constrained);  // index = -1：无网络
```
- 返回 `NULL` = 成功，否则错误串（§27.f 前缀），一律 `zm_free`。默认构建（没编 sing-box）三个函数都返回 `kernel_unavailable:`，符号表 / 鸿蒙导出检查不随变体变化（导出检查按 `//export` 自动收录）。
- `ctx` 原样回传给两个回调，Go 不解引用、不释放；平台保证在清除回调（`zs_set_platform(NULL, NULL, NULL)`）并 `zs_stop` 之前 `ctx` 一直有效。
- `find_owner` 可为 `NULL`（= 不支持按应用识别，sing-box 的 `package_name` / `user_id` 规则不命中）。

### 30.b 调用顺序与生效时机
1. `zs_set_platform(protect, find_owner, ctx)`——在 `zs_start` 之前；回调在 `zs_start` / `zs_reload` 时取快照，运行中再调 `zs_set_platform` 只影响下一次 start / reload。
2. `zs_update_interfaces(json)`，再 `zs_update_default_interface(...)`——启动前推一次当前状态；之后底层网络每次变化（`ConnectivityManager.NetworkCallback` 的 onAvailable / onLost / onLinkPropertiesChanged / onCapabilitiesChanged）都推，**先网卡列表、后默认网络**（默认网卡按 `index` 在最新列表里找，找不到只记日志、不切换）。可在 start 前后任意时刻调，运行中的 sing-box 立刻收到（重读网卡、默认网卡变了才通知出站，必要时断开旧连接重拨）。没推过网卡列表时 sing-box 自己枚举（桌面 / CI 可用；Android 11+ 普通应用读不到 netlink，**Android 必须推**）。没推过默认网络时视为未知，出站等到有默认网络。
3. `zs_start(home, config, tun_fd)`：
   - 没注册回调时 `tun_fd >= 0` → `platform_required:`（同 §27.c 第一步）；`tun_fd < 0` 照常（冒烟、本地代理）。
   - 注册了回调：配置有 `tun` 入站 → 用 `tun_fd`（见 30.c）；配置有 `tun` 入站但 `tun_fd < 0` → `platform_required:`；配置没有 `tun` 入站时 `tun_fd` 被忽略。
   - `fd` 不是 TUN 设备（`TUNGETIFF` 失败）→ 错误串含 `tun`，内核保持停止。
4. `zs_reload(config)` 沿用上次 `zs_start` 的 `tun_fd`；若此时回调已被清除而 `tun_fd >= 0` → `platform_required:`，内核保持停止。
5. `zs_stop()` 之后平台才可关闭 `tun_fd`、清除回调、释放 `ctx`。

### 30.c fd 所有权
- **`tun_fd` 归平台**（`VpnService.Builder.establish()` 的 `ParcelFileDescriptor`）。Go 在每次打开 TUN 入站时 `dup()` 一份交给 sing-tun，内核停止 / 重载时关闭的只是副本；平台在 `zs_stop` 返回后自行 `close` 原 fd（Android：`ParcelFileDescriptor.close()`，**不要** `detachFd()` 后丢掉）。
- TUN 的地址 / 路由 / MTU / DNS / 分应用由平台的 `VpnService.Builder` 决定，sing-box 不建网卡、不改路由。配置里 `tun` 入站的 `address` 须与 Builder 一致（用于识别本机地址）；`include_uid` / `exclude_uid` / `include_android_user` 在 `tun` 入站里出现 → 启动失败（分应用只在 Builder 的 `addAllowedApplication` / `addDisallowedApplication` 做）。
- `protect(ctx, fd)` 里的 `fd` 归 Go：只在回调期间有效，平台**不得** `close`、不得保存。

### 30.d `zs_update_interfaces` 的 JSON
```json
[{"name":"wlan0","index":30,"mtu":1500,"addresses":["192.168.1.5/24","fe80::1/64"],
  "flags":69,"type":"wifi","dns":["192.168.1.1"],"metered":false}]
```
- `name`（非空）、`index`（> 0，`NetworkInterface.getIndex()`）必填；`addresses` 为 CIDR（`LinkAddress.toString()` 即可）；`flags` 为 Linux `IFF_*` 位（`IFF_UP` = 0x1，`IFF_BROADCAST` = 0x2，`IFF_LOOPBACK` = 0x8，`IFF_POINTOPOINT` = 0x10，`IFF_RUNNING` = 0x40，`IFF_MULTICAST` = 0x1000）；`type` ∈ `wifi` / `cellular` / `ethernet` / `other`（大小写不敏感，缺省 `other`）；`metered` = 计费网络。同名网卡只取第一块。任何一项不合法 → 整份拒收（返回错误串，状态不变）。
- 只列底层网络（不含本 VPN 的 tun）。`zs_update_default_interface` 的 `expensive` / `constrained` 对应 `!NET_CAPABILITY_NOT_METERED` / Data Saver（`RESTRICT_BACKGROUND_STATUS_ENABLED`），只作用于默认网卡。

### 30.e 回调语义与线程
- 回调在 Go 的工作线程上**同步**调用，可能并发、可能来自任意线程：实现必须线程安全；JNI 实现需 `AttachCurrentThread`：缓存 `JavaVM*`，`GetEnv` 返回 `JNI_EDETACHED` 时 attach，并用 `pthread_key_create` 的析构函数在该线程退出时 `DetachCurrentThread`（Android JNI 要求 attach 过的线程退出前 detach；Go 的线程一般长驻，但不保证）。
- `protect(ctx, fd)`：每个出站 socket 在 connect / 首包前调用一次（TCP、UDP、DNS 上游都算）。注册了回调时 Go 强制打开 `route.auto_detect_interface`（sing-box 只在它开着时才对出站调平台 protect），core 渲染不必写；出站显式写了 `bind_interface` / `inet4_bind_address` / `inet6_bind_address` / `netns` 的，sing-box 不走自动探测，也就不经 protect——core 渲染 sing-box 配置时**不得**生成这些字段（订阅原样带来的要去掉）。Android 实现 = `VpnService.protect(fd)`；返回 0 = 已保护，非 0 = 失败，该连接以错误结束（**fail-closed**，不退回默认路由，防回环 / 泄漏）。不得阻塞（不做网络 IO、不弹 UI）；`VpnService` 已销毁时返回非 0。
- `find_owner(ctx, ip_protocol, src_ip, src_port, dst_ip, dst_port)`：`ip_protocol` 6 = TCP、17 = UDP；地址为文本（IPv4 点分 / IPv6）。返回 `malloc` 的 UTF-8 JSON `{"uid":10123,"packages":["com.example"]}`（Go 用 `free` 释放），查不到返回 `NULL`。Android 实现 = `ConnectivityManager.getConnectionOwnerUid` + `PackageManager.getPackagesForUid`（API 29+；更低版本返回 `NULL`）。可能被频繁调用，平台可按 uid 缓存包名。
- 网络推送函数（`zs_update_*`）可在任意线程调用（平台应在同一线程 / 串行队列上推送——Android 的 `NetworkCallback` 本就在同一 Handler 线程；并发调用时以最后写入的为准，不保证到达顺序）；Go 在调用线程上同步通知运行中的 sing-box，耗时短但不为零，**不要**在主线程的 `NetworkCallback` 里做别的重活。

### 30.f 错误码（§27.f 补充）
- `platform_required:` 的含义扩为：没注册平台回调就传了 `tun_fd >= 0`；或注册了回调、配置有 `tun` 入站却 `tun_fd < 0`；或 `zs_reload` 时回调已被清除。仍映射 `internal`（平台调用顺序的 bug）。
- `zs_update_*` 的 JSON / 参数错误：无前缀，映射 `internal`，诊断日志带错误串。

### 30.g 三端列
| | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|
| 必须改动 | 无（门控未开） | 无（不调 = 只能 `tun_fd = -1`） | 无（3.0 只上 mihomo） |
| 合并变体接入 | 等门控 | VPN 进程：JNI 实现 `protect`（`VpnService.protect`）、`find_owner`（可选）；`NetworkCallback` 推 `zs_update_interfaces` / `zs_update_default_interface`；`RuntimeConfig.kernel == singbox` 时 `zs_set_platform` → `zs_start(home, config, fd)`；停时 `zs_stop` → 清除回调 → 关 fd | 不适用 |
- MockEngine：无改动。
