# M2：core-ohos 全量 napi 转发（2026-12-28）

`apps/harmony/native/core-ohos/` 把 core-mobile 的 **全部** UniFFI 导出一对一转发给 ArkTS（M0 只有 5 个）。
对照 `tools/check-contract-exports.mjs` 认出的 84 个导出名：83 个函数 / 方法 + 两个构造函数（`MobileCore`、`MihomoClient`），无缺口。

| 部分 | 数量 |
|---|---|
| 顶层函数 | 5：`redactDiagnostic`、`coreGreeting`、`fetchTarget`、`isPublicFetchAddress`、`parseImportPayload`（另有 core-ohos 自己的 `version`、`greeting`） |
| `MobileCore` 方法 | 66（含 `runtimeConfig`、`runtimeConfigNotes`、`setActiveSubscription`、`nodeFunnel`、`sceneFunnel` …） |
| `MihomoClient` 方法 | 12（`version`、`policyGroups` … `setLogLevel`），全部 Promise |
| Record → `#[napi(object)]` | 45；Enum → 字符串 11 |

## 文件

- `gen-bindings.mjs`：读 core-mobile 源码（与 check-contract-exports 同一套识别规则），生成 `src/generated.rs` 与 `index.d.ts`。`--check` 只比对；core-mobile 加了导出就重跑它。新的 UniFFI Object 需要在 `src/lib.rs` 手写 napi 类再加进生成器的 `CLASSES`（生成器会报错提醒）。
- `src/support.rs`（手写）：错误、数值 / BigInt 转换、`spawn_blocking`、进度回调桥。
- `src/lib.rs`（手写）：两个类的 struct 与构造函数、`version`、`greeting`。**模块声明必须放在文件末尾**：`#[napi] impl` 只认在它之前展开过的 `#[napi(js_name)] struct`，否则按 Rust 名注册，而 napi 按 TypeId 合并类、最后注册的名字生效 —— M0 的写法其实把类导出成了 `JsMobileCore`（主机测试发现）。
- `src/host_shim.rs`、`host-test.sh`、`tests/core-ohos.test.mjs`：主机测试，见下。

## JS 侧约定（index.d.ts 头注释同）

- **节点 id 是 `bigint`**：core 的指纹是完整 64 位 xxh3（`nodes.rs fingerprint`），超过 2^53，`number` 会撞车。规则：u64 且字段 / 参数名为 `id`、`ids`、`node_id`、`previous`，以及 `scanTargets`、`globalNode` 的返回 → bigint；其它 u64（计数、字节、token、offset）→ number。⚠ harmony-app 分支 `Model.ets` 的 `NodeId = number`（注释说“指纹在 2^53 以内”）不成立，接入时要改成 bigint。
- 枚举是契约序列化名字符串（snake_case；`ImportPayloadKind` 照契约是 `clashInstall`）。未知字符串抛 `Invalid`。
- `Option`：对象字段缺省（undefined）；返回值与数组元素是 `null`；入参 undefined / null 都收。
- 错误：抛 `Error`，`message = '<MobileError 变体名>: <详情>'`（`Cancelled` 只有变体名），平台按契约 §16.b① 表映射 ErrorCode。napi-ohos 的 Promise 拒绝不能带自定义 `code`，所以放在 message 前缀。
- 进度回调 `(phase, done, total) => boolean | void`，经 threadsafe function 在主线程执行；返回 `false` 取消（下一次 onProgress 起生效，核心以 `Cancelled` 失败、旧库不变）。必须用 `FnArgs` 展开参数，裸元组会变成一个数组参数（主机测试发现）。
- 异步（Promise，tokio 阻塞线程池）：建库 4 个、`importSubscription`、`previewSubscriptionUpdate`、`updateSubscription`、`runtimeConfig`、`deleteSubscription`、`setActiveSubscription`、`syncSubscriptionRules`、`rebuildFromSubscriptions`、`compileRuleLayer`、`loadRules`、`seedKernelGeodata`、`compileGeo`、`compileRuleProvider`，及 `MihomoClient` 全部方法。其余同步（查询类在千万级库上也是毫秒级）。
- `BuildReport` 改为与 UniFFI 同形：`{ total, skipped, diff: { added, removed, kept }, tookMillis }`（M0 是拍平的）。

## 构建与核对（沙箱 aarch64，2026-12-28，main cd4ddac）

`CARGO_TARGET_DIR=/tmp/core-ohos-target apps/harmony/native/core-ohos/build.sh`：release，约 46 s（依赖已缓存）。
- `libcore_ohos.so` 5,336,960 字节（strip-all 后 4.3 MB；M0 只引用 5 个 API 时 1.26 MB，现在整个 core 都被引用）。`check-ohos-so.sh` PASS：无 TLS 重定位 / PT_TLS / DF_STATIC_TLS；`DT_NEEDED` 只有 `libace_napi.z.so`、`libc.so`；SONAME `libcore_ohos.so`。
- 动态导出只有 `napi_register_module_v1`；无 `uniffi` 符号；主机垫片符号不进鸿蒙构建。
- 57 个 `napi_*` 导入全部在 SDK 6.1 sysroot 的 `libace_napi.z.so` 里有定义（`llvm-nm -D` 比对）。
- index.d.ts 里 86 个函数 / 类 / 方法名都出现在 .so 的字符串表里；`tsc --strict` 通过。
- `node tools/check-contract-exports.mjs`：`contract covers all 84 UniFFI exports and 60 types; core-ohos 132 napi exports consistent with index.d.ts`。

### feature script / unlock（契约 §26.f / §24.e，2026-12-29）

默认不带（CI 的 ohos 作业不保证 libclang / cmake / rustc ≥ 1.91）。打开：
`ZEPHYR_OHOS_FEATURES=script,unlock CARGO_TARGET_DIR=/tmp/core-ohos-target apps/harmony/native/core-ohos/build.sh`。
- `script`：rquickjs-sys 走 bindgen，要 libclang（`LIBCLANG_PATH`，沙箱用 `$OHOS_TOOLS/llvm19-root`；`libclang-19.so.19` 须在其 `usr/lib/aarch64-linux-gnu/`）；clash-prism-script 要 rustc ≥ 1.91，脚本在默认工具链更旧时切 `RUSTUP_TOOLCHAIN=1.92.0`。
- `unlock`：aws-lc-sys 对 ohos 只能走 CMake 构建器。要真 cmake 二进制（pip 包的 `bin/cmake` 是 Python 包装，脚本改用 `cmake/data/bin`）和 ninja；工具链文件由 `CMAKE_TOOLCHAIN_FILE_aarch64_unknown_linux_ohos` 给（OHOS_NDK_HOME 不能去掉，napi-build-ohos 要它）。混合 NDK 没有 `build/cmake` 时，脚本在 `native/build/ohos-native` 拼一份（复制 SDK 的 `build/cmake`，llvm / sysroot 链到混合 NDK）。
- 两者都开时 `libcore_ohos.so` 约 12.6 MB（不开约 4.3 MB）；check-ohos-so PASS。ArkTS 侧按 typeof 判断，.so 不带时 `overrideScriptSupported()` / `unlockAvailable()` 为 false，入口整体隐藏。

## 主机测试

`CARGO_TARGET_DIR=/tmp/core-ohos-host apps/harmony/native/core-ohos/host-test.sh`：同一份 napi 代码编成主机 `.node`，Node.js 22 加载，`node --test` 跑 6 组：d.ts 声明的名字全部导出；顶层函数；mock 建库 → 查询 → bigint id → 延迟 → 场景 → 错误前缀；进度回调阶段字符串与取消；订阅导入 → `setActiveSubscription` → `runtimeConfigNotes` → `runtimeConfig`（含枚举入参校验）→ 删除；`MihomoClient` 连不上时 Promise 拒绝。结果 6/6 通过（连跑 3 次）。

napi-ohos 按 ArkNAPI 的行为写了两处，Node 上不成立，`src/host_shim.rs` 只在主机构建里截住（build.rs 给主机加 `-Wl,-Bsymbolic`）：
1. 模块构造函数把栈上的 `napi_module` 交给 `napi_module_register`，ArkNAPI 拷贝、Node 只存指针 → 加载即 SIGBUS。垫片空实现，Node 照惯例 dlsym `napi_register_module_v1`。
2. `napi_wrap` 后 `napi_reference_unref` 一次（ArkNAPI 引用初始计数 1，Node 是 0）→ Node 上构造抛 “Failed to ref class”。垫片转发给 Node 实现，计数已为 0 时当成功。

沙箱注意：`/workspace` 是 juicefs，dlopen 映射其上的 `.node` 会 SIGBUS，target 目录要放 `/tmp`。只验证了 Linux 主机（macOS 没有 -Bsymbolic 这条，类相关用例会失败）。

## 未做

- 真机 / 模拟器上 dlopen 与调用（主机测试覆盖的是转换层，不是 ArkNAPI 本身）。
- ArkTS 侧接入（harmony-app 分支的 `NativeEngine.ets` / `Model.ets` 要跟上 bigint id、嵌套 `BuildReport`、null 返回）。
- x86_64（模拟器）目标。
