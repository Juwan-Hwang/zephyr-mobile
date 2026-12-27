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

### 仍是桩（`internal "not implemented: …"` 或空流）

需要运行中的 mihomo（下文 §2）：`traffic` / `recentTraffic` / `usageToday`、`activeConnections` / `recentHosts`、`logs`、
`policyGroups` 流 / `groupMembers` / `selectInGroup`、`connectionTrace`、`testLatency`（§14.u 未连接走 TCP 握手、
连接时走 `zm_url_test`）、`retestScene`、扫描进度。另外：`localProxyCredential`（需要 CSPRNG + 落盘）、
`needsReload` 的重载与设置 / 订阅变更后的热重载（§16.b③、§16.f E33、E15）、`Corrupt` 时先 `rebuildFromSubscriptions`。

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
5. `localProxyCredential`、热重载（`zm_reload` 已有绑定，调用方未接）、x86_64 模拟器目标。
6. `tools/build-mihomo.sh`（A 的）无需改动：`OUT=$PWD/apps/harmony/native/out`（绝对路径，脚本会 cd）可直接产出到打包目录。
