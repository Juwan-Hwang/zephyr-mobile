# M1：NativeEngine 接 core-ohos、VPN 通路第一步（2026-12-28）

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

### 缺什么才能真的跑起 mihomo

1. **libzmihomo.so（ohos arm64）的构建脚本进仓库**：mihomo-mobile 用 go-patch 1.27.3（`GOOS=openharmony`）编 c-shared。
   沙箱里有一份 11 月 19 日的实验产物（`/workspace/repos/zephyr-mobile/apps/harmony/native/out/arm64-v8a/libzmihomo.so`，
   73 MB，来自已撤掉的 #245 实验脚本），版本落后于 main 的 mihomo v1.19.35，不能直接用。
2. **NAPI 胶水**：`libzmihomo.so` 只有 C ABI（`zm_start` / `zm_reload` / `zm_stop` / `zm_running` / `zm_traffic` /
   `zm_url_test` / `zm_logs` / `zm_version` / `zm_free` …，见 `vpn/MihomoNative.ets` 头注释），ArkTS 调不到。需要一个小的
   napi 模块（Rust napi-ohos 或 C，`dlopen` / 链接 libzmihomo.so，阻塞调用走 async work），实现 `MihomoNative` 接口并在
   扩展进程 `Mihomo.set(...)`。
3. 运行配置里鸿蒙特有的点待真机核实：tun fd 由系统 VPN 框架所有（mihomo 停止时不能 close）；`protectProcessNet` 后
   扩展进程出站不进隧道；控制口 unix socket 在 UI 进程能否连上（同沙箱、不同进程）。
4. 启动意图 v1 只带 mode / mtu / ipv6：DNS、TUN 栈、本地代理现在用 §16.c 默认值，需写进意图（v2）或由扩展读 preferences。
5. 真机 / 云调试：`ConfigProbeTunBridge` 路径要在设备上看 hilog（tag `ZephyrVpnExt`：`bridge config-probe`、
   `runtime config built: N bytes, tun fd F`、§23.c 的 notes 行）确认 fd 与配置生成；签名 HAP：
   `/workspace/work/hmos-build/m1-ready.hap`（沙箱，未入库）。
