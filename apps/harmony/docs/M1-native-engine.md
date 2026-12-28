# M1：NativeEngine 接 core-ohos、VPN 通路（2026-12-28）

分支 `agent/d/m1-native-engine`，叠在 `agent/d/harmony-app`（#246）上，合入了 `agent/d/core-ohos-m2`（#355）。
默认引擎仍是 MockEngine；真实引擎按原开关启用：

```
hdc shell aa start -a EntryAbility -b com.juwanh.zephyr --pb zephyr.nativeEngine true
```

## 1. NativeEngine（engine/native/）

| 文件 | 作用 |
|---|---|
| `CoreOhos.ets` | 唯一静态 `import core from 'libcore_ohos.so'` 的文件；导出 `coreBindings()`（.so 缺失 → undefined） |
| `CoreBindings.ets` | 模块级函数的接口（`openCore`、`mihomoClient`、`redactDiagnostic`、`fetchTarget`、`isPublicFetchAddress`、`parseImportPayload`）+ `coreDirOf(filesDir)` |
| `NativeEngine.ets` | `ZephyrEngine` 实现，`NativeEngine.create(filesDir)` 动态 import `CoreOhos` |
| `SubscriptionFetch.ets` | 订阅拉取的平台一半（§16.i）：`fetchTarget` 校验 → 首跳 DNS 结果 `isPublicFetchAddress` → `http` GET（32 MB、15 s / 30 s、最多 5 次重定向） |
| `../CoreErrors.ets` | §16.b① 表：napi message 前缀（`<MobileError 变体>: <详情>`）→ `ErrorCode`，含调用处覆盖；`tests/node/cases/coreerrors.mjs` 逐行比对 |

类型：`entry/src/main/cpp/types/libcore_ohos/index.d.ts` 与 `native/core-ohos/index.d.ts` 是同一份生成结果
（`gen-bindings.mjs` 两处同写，`--check` 同查）。`NodeId` 改为 `bigint`（核心指纹是完整 64 位）；Mock id 同样包成 bigint。

核心数据目录：`filesDir/core`（UI 与 VPN 扩展进程共用）。mihomo 控制口：`filesDir/mihomo/ctl.sock`。

### 已下沉到核心

订阅（本地配置导入、URL 拉取导入、预览更新、更新、全部更新、删除、设为生效、`runtimeConfigNotes`）、节点库（索引 + testedCount、
查询、分页 + 缓存延迟、StaleToken 用原查询重查一次、详情）、场景（列表、候选、预览 / 切换、来源、例外、4K 过滤预览 / 设置、
漏斗）、规则（统计、测试 + 场景补充）、全局出口（预览 / 设置）、连接轨迹覆写、`redactDiagnostic`、`parseImportPayload`、
storage（核心 + `statfs`）、测速有效期（`setLatencyTtlHours`）、命令建议（与 Mock 同一套纯逻辑，场景取自核心）。
已连接时经 `MihomoClient` 转发：`setMode`、`setGlobalNode` / 场景切换的热切（`selectInGroup`，`needsReload=false` 时）、
`testGroup`、`closeConnection`、`closeAll`、`setLogLevel`。

### 仍是桩

`sceneFailovers`（场景故障探测，§17.c E21 待真机定后台能力）、`Corrupt` 时先 `rebuildFromSubscriptions`。其余运行中内核接口见下文 §3（M1c）。

### 测试

- `apps/harmony/tests/node/run.sh`：tsc + lint + 运行时用例；`cases/nativeengine.mjs` 默认只测“.so 未打包”分支。
- `CORE_OHOS_NODE=<主机 core_ohos.node> apps/harmony/tests/node/run.sh nativeengine`：用 core-ohos 主机构建
  （`CARGO_TARGET_DIR=/tmp/core-ohos-host apps/harmony/native/core-ohos/host-test.sh` 的产物）跑真实 napi 层：
  本地导入 → 索引 / 查询 / bigint 行 → 详情 → 错误映射（node_not_found / scene_not_found / rule_input_invalid /
  subscription_invalid / subscription_not_found）→ 场景切换 → 规则 → notes → storage → 连接 / 断开 → 删除；
  以及 §2 的扩展侧 runtimeConfig。沙箱里 `.node` 要放 `/tmp`（juicefs 上 dlopen 会 SIGBUS）。

### HAP 打包

`tools/build-hmos.sh` 把 `native/out/<abi>/*.so` 拷进 `entry/libs/<abi>/`（`NATIVE_LIBS=0` 关闭）。先
`CARGO_TARGET_DIR=/tmp/core-ohos-target apps/harmony/native/core-ohos/build.sh`。HAP 里是
`libs/arm64-v8a/libcore_ohos.so`（5.3 MB，未 strip：hvigor 调 SDK 的 x86 `llvm-strip`，aarch64 沙箱里没有包 qemu，
只是 WARN）。注意 `tools/build-hmos.sh` 的 `HMOS_WORK_DIR` 默认是共享目录，并行构建时各用各的。

## 2. VPN 通路（第一步）

- `vpn/CoreRuntimeConfig.ets`：扩展进程里打开同一个核心目录，取生效订阅（列表第一个），按启动意图 + tun fd 组
  `RuntimeOptions`（`tun.fileDescriptor = fd`、`controllerSocket`、`mode`、MTU 夹到 [1280, 9000]、`findProcess=false`、
  `logLevel=info`），调 `runtimeConfig`；生成前按 §23.c 打一行 `runtimeConfigNotes`。
- `TunBridges.pick(mihomo, home, config, allowSimulated)`：
  内核胶水可用 → `NativeTunBridge`（runtimeConfig → `zm_start`）；
  有核心但内核胶水缺失且是真实引擎（`allowSimulated=false`）→ **`ConfigProbeTunBridge`**：照常 `create(VpnConfig)` 拿 fd、
  生成配置（fd 写进 `tun.file-descriptor`），然后**失败关闭**（`core_crashed: libzmihomo napi not available (runtime config ok: N bytes, tun fd F)`），
  扩展拆掉 tun 并回报 FAILED——没人读 tun 时不能显示“已连接”；
  Mock 引擎（允许模拟）→ `SimulatedTunBridge`，且不打开核心。

### 内核胶水（M1b，2026-12-28）

- **libzmihomo.so**：`tools/build-mihomo.sh ohos`（A 的脚本，原样使用）。沙箱：
  `GO_OHOS_ROOT=/workspace/tools-ohos/go-ohos/go OHOS_NDK_HOME=/workspace/tools-ohos/ohos-ndk-arm64 OUT=/tmp/zmh/out BUILD_DIR=/tmp/zmh/work tools/build-mihomo.sh ohos`
  （`apps/harmony/native/scripts/env.sh` 给出这两个路径；GOCACHE / 构建目录放 /tmp），约 9 分钟（2 核，依赖已缓存）。
  产物放 `native/out/arm64-v8a/`（不入库；或直接 `OUT=<仓库绝对路径>/apps/harmony/native/out`）。go1.27.3（go-patch）+ mihomo v1.19.35 + gvisor fstat 补丁：
  73,917,376 字节；只有 1 个 `R_AARCH64_TLSDESC`、PT_TLS 0x10、无 `DF_STATIC_TLS`；`DT_NEEDED` 只有 `libc.so`；
  SONAME `libzmihomo.so`；14 个 `//export` 全部导出（`check-ohos-so.sh --expect` PASS）。LOAD 对齐 0x1000。
- **mihomo-ohos**（`native/mihomo-ohos/`，Rust napi-ohos，与 core-ohos 同一套工具链）：`libmihomo_ohos.so` 426 KB，
  `dlopen` libzmihomo.so（不进 DT_NEEDED：缺库时模块照常加载，`load()` 返回原因）。17 个导出见 `index.d.ts`（手写，
  `gen-dts.mjs` 与 `src/lib.rs` 的 `#[napi]` 核对并同步到 `entry/src/main/cpp/types/libmihomo_ohos/`，`--check` 只比对）。
  `start` / `reload` / `urlTest` 走 napi_async_work（Promise），其余同步；返回 `char*` 的都由本层 `zm_free`。
  `setSocketHook(fn, timeoutMs)`：Go 线程上的 C 钩子经 threadsafe function 排到 ArkTS 主线程，等 `boolean | Promise<boolean>`，
  false / 抛错 / 拒绝 / 非布尔 / 超时（默认 5 s）都拒连（返回码 1 / 4 / 4 / 4 / 3，见 lib.rs）。
  `build.sh`：release + `check-ohos-so.sh` PASS（无 TLS 重定位 / PT_TLS；`DT_NEEDED` 只有 `libace_napi.z.so`、`libc.so`；
  50 个 `napi_*` 导入全在 SDK 6.1 sysroot 的 `libace_napi.z.so` 里）。
  `host-test.sh`：主机 `.node` + `tests/fake_zmihomo.c`（zm_* 替身），4 组用例（导出与 d.ts 一致、未加载、各调用、钩子同步 /
  Promise / 拒绝 / 抛错 / 超时 / 卸载）。
- **ArkTS**：`vpn/MihomoOhos.ets`（唯一静态 import `libmihomo_ohos.so`，`NapiMihomoNative`）、`vpn/MihomoLoader.ets`
  （动态 import → `load()` 先按 soname、再按 `/data/storage/el1/bundle/libs/arm64/libzmihomo.so` → `Mihomo.set`）。
  扩展只在真实引擎（`allowSimulated = false`）时 install；Mock 引擎不加载内核。加载成功 → `NativeTunBridge`（runtimeConfig →
  `zm_start`）；失败 → 仍是 `ConfigProbeTunBridge` 失败关闭，hilog `mihomo napi unavailable: <原因>`。
  `TunBridges.SOCKET_PROTECT = true`：Native 时装钩子 → `VpnConnection.protect(fd)`，protect 失败拒连；teardown 先卸钩子再 destroy。
- **启动意图**：v1 增加可选 `dns` / `tunStack` / `localProxy`（UI 从设置写入；旧文件照常可读，字段坏了只丢该字段）。
  扩展 `CoreRuntimeConfig.settingsOf(intent)` 叠在 §16.c 默认值上。本地代理开了鉴权时需要凭据（`localProxyCredential` 未实现）：
  不开本地代理并打警告，不退回无鉴权。
- **测试**：`tests/node/cases/mihomo.mjs`（意图可选字段、settingsOf / options、未打包分支）；
  `MIHOMO_OHOS_NODE=/tmp/mihomo-ohos-host/aarch64-unknown-linux-gnu/debug/mihomo_ohos.node ZMIHOMO_FAKE=…/libzmihomo-fake.so
  apps/harmony/tests/node/run.sh mihomo` 走真实 napi 层 + 替身（MihomoLoader 后备路径、错误串、core_crashed、钩子）。
- **HAP**：`libs/arm64-v8a/` 下 `libcore_ohos.so` 5.3 MB、`libmihomo_ohos.so` 0.4 MB、`libzmihomo.so` 73.9 MB（HAP 里不压缩），
  签名 HAP 约 82.6 MB：`/workspace/work/hmos-build-m1/m1b-ready.hap`（沙箱，未入库）。

### 真机前仍待核实 / 未做

1. **dlopen 路径**：扩展进程里按 soname 能否找到 `libzmihomo.so`（看 hilog `mihomo napi loaded: mihomo v1.19.35` 或
   `mihomo napi unavailable: dlopen …`）；后备绝对路径是推测值。Go c-shared 在 ArkTS 线程 / 扩展进程里初始化是否正常（M0 只验过符号与重定位）。
2. **tun fd / protect**：mihomo 读系统 VPN 框架给的 fd（gvisor fstat 补丁）；`protect(fd)` 每个出站 socket 一次 IPC 的开销与是否必要
   （`SOCKET_PROTECT` 可关掉对比 `protectProcessNet` 单独是否够用）。钩子等待期间 ArkTS 主线程若被同步调用（`stop()`）占住会等到超时。
3. **控制口**：UI 进程能否连上扩展进程的 `filesDir/mihomo/ctl.sock`（同沙箱不同进程）；NativeEngine 的运行中接口（traffic / 连接 /
   日志 / 策略组 / 测速）仍是桩，下一步接 `MihomoClient`。
4. **地理数据**：规则要 geoip / geosite 时 zm_start 前会下载（默认 15 s 上限，走钩子 protect）；可改为核心 `seedKernelGeodata`。
5. ~~`localProxyCredential`、热重载~~（M1c 已接，见 §3）；x86_64 模拟器目标。
6. `tools/build-mihomo.sh`（A 的）无需改动：`OUT=$PWD/apps/harmony/native/out`（绝对路径，脚本会 cd）可直接产出到打包目录。

## 3. 运行中内核（M1c，2026-12-28）

libzmihomo.so 只在 VPN 扩展进程里加载；UI 进程的 NativeEngine 分两路拿运行中数据：

| 数据 | 通道 | 说明 |
|---|---|---|
| 策略组 / 组成员 / 选择 / 测组、活动连接、最近主机、连接轨迹、关连接、模式、日志级别 | `MihomoClient`（core-ohos，`filesDir/mihomo/ctl.sock`） | 有订阅者且已连接时轮询：连接 / 主机 1 s，策略组 3 s（内容变了才推）。运行中成员 id = `LiveNames.idOf`（64 位 FNV-1a 取负，与库行 id 不相交），`selectInGroup` / `setGlobalNode` 按名字反查。轨迹 `via` = 链去掉首尾，DIRECT → 无节点。未连接：组成员空页、轨迹 `not_running`。 |
| 流量、今日用量、最近速率 | 扩展写 `filesDir/vpn/live.json`（1 Hz）/ `usage.json`（≤ 5 s + 停止时） | MihomoClient 没有流量接口；契约 §17.c 也定了鸿蒙记账在扩展。`vpn/LiveChannel.ets`：`UsageLedger`（同 Android / iOS：24 小时桶、在线时长、计数变小 = 内核重启、跨天清零、`tunnelStarted` 后首个读数全算）、`TrafficHistory`（300 s，#208 回填）。UI：`traffic()` 只推 3 s 内的新样本；`recentTraffic` = 扩展的最近速率 + 本进程刚读到的；`usageToday` 账本空 = 真实的 0（不造数），regions = 场景 + 全局出口的不同地区，fastest = 有效期内最快。 |
| 日志 | 扩展把 `zm_logs` 增量 + 自己的行追加到 `vpn/kernel-log.jsonl` | 每行 `{b, n, t, l, m}`（写方启动时刻 + 行号）；> 256 KB 改写为最后 500 行且 ≤ 128 KB。UI 按字节偏移尾读（inode 变 / 变短 → 从头读，只要比上次新的 (b, n)），首次只回放最后 200 行。启动失败时扩展先 drain 内核行再写 `start failed: <code> <message>`，日志页看得到原因。 |
| 测速 | 本进程 | §14.u 未连接：`tcpPingTargets` → `TcpPinger`（DNS 后 `TCPSocket.connect`，3 s 超时 -1，进程级 32 并发）→ `recordLatencies`。§14.w 已连接：`latencyTestBatch` → **UI 进程**动态加载 MihomoLoader 后 `zm_url_test`（不依赖 zm_start；整个 bundle 在 `blockedApplications`，测速出站不进隧道）→ `recordUrlTest`；加载不了内核或 urlTest 抛错 → 该批退回握手。负 id（运行中成员）跳过。 |
| 场景重测 | 本进程 | 同 Android：已连接测场景组 + 按 `scanQuery` 扫池（≤ 512、64 一批，`scanProgress`）。 |

### 热重载（§16.b③ / E15 / E33 / §22.a）

- 协议：UI `VpnController.reload(onlyIfChanged)` 写 `vpn/reload.json`（`{generation, seq, onlyIfChanged}`，seq 递增）→ 扩展 `LiveSampler` 4 Hz 读，只认本实例 generation 且比启动时更新的 seq → `ZephyrVpnExtAbility.reloadWith`：重读意图（UI 已 `StartIntentStore.amend` 热生效字段：模式 / DNS / 本地代理，generation 不变；MTU / IPv6 / TUN 栈需重连不改）→ 重读凭据 → `CoreRuntimeConfig.provider` → `NativeTunBridge.reload`（同一 tun fd，`configFingerprint` 不变且 onlyIfChanged → 跳过）→ `zm_reload` → `vpn/reload-result.json`。UI 等 25 s，100 ms 轮询；扩展停了 / 超时 → `core_crashed`。
- 码：写请求失败按 §16.b① Io（`storage_full` / `internal`）；扩展生成配置失败按 §16.b①；`zm_reload` 失败 `core_crashed`。
- NativeEngine.`reloadIfRunning`：未连接不做；VPN STARTING → `PendingReload` 排队（合并，有一个强制就强制），`connect()` 后补一次（失败只记日志）；已连接 → amend + reload。断开 / 连接失败丢弃排队。
- 调用方（同 Android CoreEngine）：`applySceneChange`（不需重载 → 热切，需要 → 重载；失败 `applySceneChange(previous)`）、`setGlobalNode`（needsReload 先重载，然后总是 `selectInGroup("GLOBAL")`；失败恢复原出口；负 id 先按名字换库行）、`overrideHost`（恢复原覆写或 unchanged）、`setSceneException`（恢复原节点或 null）、`setSceneSource`（auto 换点需重载时恢复来源 + 节点）、`setSceneNodeFilter`（恢复原过滤）、`updateSubscription` / `updateAll`（合并一次、onlyIfChanged，更新本身不回滚）、`setActiveSubscription`（顺序变了才重载，不回滚）、`updateSettings`（DNS / 本地代理变了才重载；失败恢复设置、有效期、各订阅间隔并抛错，SettingsStore 不写盘）、`resetLocalProxyCredential`（本地代理开 + 要密码时重载，失败放回旧密码）。`setMode` 热切后也 amend 意图（扩展重启仍是该模式）。
- `updateSettings` 顺带补了 §16.c / §16.g②：改“自动更新间隔”时对每个 `autoUpdateHours > 0` 的订阅 `setSubscriptionAutoUpdate`。

### 本地代理凭据（§16.g①）

`vpn/LocalProxyCredentials.ets`：`zephyr:<24>`，字母表去掉 0 O 1 l I，`cryptoFramework.createRandom` 拒绝采样（字节 < 224）。存 `@kit.AssetStoreKit`（alias `zephyr.local-proxy-credential`，`DEVICE_FIRST_UNLOCKED`，不进备份），UI 与扩展同一应用身份。只在 UI 进程生成：连接前（`ConnectionCoordinator.ensureCredential`）与运行中打开“需要密码”时先 `get()`；扩展只 `peek()`，读不到 → 本地代理不开并警告，**从不**退回无密码。E12 的私有探测端口鸿蒙未做（§17.c 待定）。

### 地理数据（§20.d）

core-ohos 导出了 `seedKernelGeodata`（index.d.ts），所以三步都做：
1. `tools/build-hmos.sh` 2d：仓库根 `tools/fetch-geodata.sh`（`tools/geodata.lock` sha256）→ `rawfile/geodata/{geoip.metadb, GeoSite.dat}`（约 12.8 MB，不入库；`GEODATA=0` 关，拉取失败只警告）。
2. 扩展每次 zm_start 前 `prepareGeodata`：`BundledGeodata.install`（`getRawFdSync` 按 offset/length 分块拷到 `filesDir/mihomo/<name>.<t>.zgtmp` → fsync → 改名；已有不覆盖；残留临时文件清掉）→ `seedKernelGeodata(home)` → 快照齐全 `zm_set_geodata_timeout(0)`，否则 -1（默认 15 s）。都不阻断启动。
3. `geodata missing:` 原样进内核日志 / 错误详情（扩展写 FAILED 与 `start failed:` 行）。
另：zm_start 成功后最多等 1.5 s 认 TUN 结论（`TunStartCheck`，同 Android：`Start TUN listening error:` → 停内核、报 `tun start failed: …`）。

### 测试

- `tests/node/cases/live.mjs`（不需要 .so）：TrafficHistory、UsageLedger（重启 / 跨天 / 在线）、usage 编解码、内核日志追加 / 尾读 / 多字节偏移 / 半行 / 轮转不重复 / 新 boot、配置指纹、LiveSampler（live.json、usage 落盘、旧请求与别的 generation 忽略、reload 结果、日志行）、`amend`、凭据（拒绝采样格式、peek / reset / restore、写失败抛、Asset 替身跨实例）、LiveNames、PendingReload、TcpPinger 并发 ≤ 32、geodata 挑选、TUN 结论、`NativeTunBridge.reload`（未运行 / 跳过 / 失败 / 生成配置失败）。
- `cases/nativeengine.mjs` 的 “nativeengine live” 段（`CORE_OHOS_NODE`）：真实核心 + 假 RuntimeHooks：未连接不重载、连接中排队且 connect 补一次、场景 / 例外 / 设置 / 换密码失败回滚、MTU 不重载、live.json / usage.json / 内核日志进流、控制口不在时报错不造数、握手测速记 -1 并进缓存、retestScene、断开后空页 / `not_running`。
- 沙箱另一个代理也在同一 worktree 跑 `tests/node/run.sh` 时 `.out/` 会互相删；可把 `tests/node` 拷到 /tmp 用 `REPO=<仓库> sh run.sh` 跑（`model/licenses.mjs` 需要在仓库里跑）。

### 真机待核实（M1c 新增）

1. UI 进程连扩展进程的 `ctl.sock`（同沙箱不同进程，MihomoClient）；连不上时组 / 连接 / 轨迹都只报错，不影响隧道。
2. UI 进程 dlopen libzmihomo.so 做 `zm_url_test`：Go 运行时在 UI 进程里的内存（应只在已连接测速时加载一次）；出站确实绕过隧道（bundle 在 blockedApplications）。
3. VPN 扩展进程能否用 `@kit.AssetStoreKit`（扩展 API 白名单）；不能时本地代理按失败关闭不开，需改为 UI 经意图传递或别的安全存储。
4. `context.resourceManager.getRawFdSync` 在扩展进程可用；13 MB 拷贝耗时（首次启动）。
5. 扩展每秒原子改写 live.json 的开销 / 闪存写入（必要时降到 2 s 或只在 UI 前台时写）；UI 退后台被冻结后回前台读 usage.json 是否连续。
6. `zm_reload` 后 ctl.sock 是否重建、NativeEngine 缓存的 MihomoClient 下一次调用能否照常连上。

## 4. 审查 #367 修复与订阅自动更新（2026-12-29）

### 订阅拉取（§16.i / §17.d）
- 隧道运行（或正在起）时经回环 mixed 端口拉取：`SubscriptionFetch` 的 `usingProxy = {127.0.0.1, localProxyPort}`，端口要密码时带 `zephyr:<24>`（Asset 只读 `peek`）。鸿蒙目前只有用户开了本地代理才有该端口（E12 常开私有端口未做）：没开 / 读不到凭据 → `subscription_fetch_failed`（`NativeEngine.DISCONNECT_TO_UPDATE`），**不直连**。SSRF 逐跳校验不变。
- 一个 30 s 总截止（`TOTAL_TIMEOUT_MS`）覆盖 DNS、每跳请求与读正文：每跳只拿剩余预算，到点以 `subscription_fetch_failed` 结束。
- UA：`Zephyr/<versionName> (HarmonyOS <distributionOSVersion>) clash.meta mihomo/<zm_version>`；App / 系统版本由 EntryAbility `setClientInfo` 注入，mihomo 版本取本进程测速内核（只试一次，拿不到写 unknown）。

### 连接与回滚
- 连上之后（排队的重载之后）`applyAfterConnect`：连接中改的模式 `setMode`、连接中热切的场景 / 来源选择 `selectInGroup`、核心存着的全局出口 `selectInGroup("GLOBAL", …)`（离线选的出口配置里只带节点，不会被选中）；全局出口选不上 → 不显示为当前出口（仍保存）。
- 场景回滚：先写回原节点，再 `setSceneSourceQuiet(原来源)`（`applySceneChange` 会把来源改成 manual）。首次选择（原来没有节点）核心没有“清空选择”接口，新节点仍留着——待 core-mobile 补 API。
- 删除生效订阅：运行中 / 连接中用新的第一个订阅重载；删光 → 断开并 `RuntimeHooks.stop()`。
- `VpnController.reload` 串行：请求文件只有一份，上一个回结果前不写下一个。
- 设置回放 `restoreSettings`：不批量改写各订阅自动更新间隔、不重载（§16.c 只在用户改全局值时改写）。
- 地理数据：快照 + `ASN.mmdb` + `GeoIP.dat` 都在内核目录才 `zm_set_geodata_timeout(0)`，否则 -1（`BundledGeodata.timeoutFor`）。

### 订阅自动更新（§16.c / §16.f / §29.c）
- `NativeEngine.updateDue()`：核心 `dueSubscriptions` → 逐个拉取更新（单个失败留到下次）→ 一批至多一次重载：本批有 `isActive && contentChanged` → 强制重载；否则 `onlyIfChanged`（扩展重新生成配置，与在用的文本不同才 `zm_reload`）。隧道没在跑不重载、连接中排队；重载失败只记日志。运行中没有回环端口时整批推迟到断开后。`updateSubscription` / `updateAll` 同一规则（`reloadAfterUpdates`）。
- 调度 `app/SubscriptionAutoUpdate.ets`（UI 进程）：启动时一次、每小时一次、回前台一次（节流 15 分钟）、从已连接变为断开时一次（不节流）；单飞；`updateOnWifiOnly` 时非 Wi‑Fi 跳过。
- 不用 WorkScheduler：它在独立进程里要再打开一份核心目录，与 UI / 扩展进程的核心实例并发写，UI 的内存状态会过期；且运行中无回环端口时本来也要推迟。真机后若要进程死后也更新，再评估“扩展进程内更新 + UI 重开核心”。
- 测试：`tests/node/cases/nativefake.mjs`（JS 替身核心 / 控制口 / 请求，不需要 .so）。
