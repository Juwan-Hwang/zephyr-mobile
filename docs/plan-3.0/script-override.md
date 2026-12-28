# 移动端脚本覆写设计（草案）

> **实现状态（2026-12-29）**：core 已按本稿第三节实现 v1 子集——每订阅一段 JS、订阅物化时执行、禁止键恢复、32 MB / 3 秒、无跨运行 KV，接口与差异见契约 §26（`setOverrideScript` / `overrideScript` / `overrideScriptStatus` / `testOverrideScript` / `overrideScriptSupported`）。第四节的覆写列表模型（多脚本、作用域、排序、远程、导入导出、Prism YAML）未做，见 §26.g。

**一、桌面现状**（origin/main 44e89020）
- 存储：`prism/overrides/meta.json` 加 `{id}.js` / `{id}.prism.yaml`。每项有 enabled、order、global/profile_ids、Local/Remote(url)。数据模型已在 `zephyr_core::config::OverrideItem/OverrideLog`，带 uniffi derive。
- 时机：`override_apply_all` 在内核启动后对 `run_config.yaml` 执行：先跑 Prism YAML 批次，再跑 JS 批次。JS 批次只加载一次配置，在内存里依次执行 `ScriptRuntime::execute_with_write`，写回一次，热重载一次。单个脚本失败不会中断整个批次。限流为每 10 秒 5 次。
- 输入输出：脚本必须定义 `main(config)`，返回普通对象，不能返回 Promise 或数组。可用全局对象有 `config/utils.proxies|rules|groups/patch/store/env/log`。结果包括 success、error、duration_us、config_modified、logs 和 patches。
- 写回清洗：`write_running_config` 会去掉控制面键和危险键（provider path），恢复脚本没改过的 path，并把 controller/secret 重新注入为 App 自己的值。
- 限制（ScriptLimits 默认值）：执行 5 秒，内存 50 MB，循环 10 万次，递归 32 层，配置上限 10 MB。用户可调范围是 0.1–300 秒、1–512 MB。
- 沙箱：QuickJS 本身没有网络、文件和进程 API。加固时删掉 eval/Function，锁住构造器，冻结 API 对象。`allow_*` 开关只影响词法拦截，不会给脚本新能力。
- KV：脚本里的 `store` 是每个 ScriptRuntime 新建的内存库，只在同一批次内共享。`kv_store.db` 由于没开 `persist-store`，实际也退回内存模式，而且没有接给脚本。所以 KV 目前不能跨运行持久化。

**二、可复用部分**
- `clash-prism-script` 是纯 Rust 加 C（rquickjs 打包了 quickjs-ng，用 cc 编译），没有 Tauri 依赖，core-mobile 可以直接依赖。版本要上 0.3.1：分支 chore/prism-0.3.1 已经把 rquickjs 升到 0.15，修复了 RUSTSEC-2026-0709。0.3.1 要求 clash-prism-core 也是 0.3.1，所以 core-mobile 和 vendor/zephyr 必须一起升，不能停在 0.1.5。
- 交叉编译坑：rquickjs-sys 0.15 自带的绑定里没有 `aarch64-apple-ios*`、`*-linux-android`、`*-linux-ohos`，必须开 `bindgen` feature。这样三端 CI 都要装 libclang 并配好 sysroot。
- App Store：QuickJS 只是解释器，没有 JIT，不需要可执行内存，符合 2.5.2。远程脚本也只改代理配置，不改 App 功能。
- 体积：估计每个架构增加 1–1.5 MB（strip 后），需要在 lto=fat 下实测。
- 需要移植但不能直接复用的：`execute_batch_pipeline` 和写回清洗都写在桌面的 src-tauri 里，要在 core-mobile 重写约 200 行。zephyr_core 的 sanitizer 可以复用。

**三、运行位置**
- 在 App 进程内执行（Android/ohos 的 core 进程，或 iOS 主 App），不进 iOS NE。NE 不链接 Rust，内存上限约 50 MB。
- 建议改成"订阅物化"时执行，而不是像桌面那样在启动后改运行配置：生效 body = enabled 脚本按 order 处理原始 body，再走 normalize_body。节点库、001.zr、`runtimeConfig` 都读生效 body。
  - 这样场景组引用的节点名和脚本改名、删节点后的结果一致。
  - `runtimeConfig` 保持便宜且确定，场景切换和 reloadConfig 不会重跑 JS。
- 生效 body 按（原始 body hash + 脚本内容 hash + 顺序 + 作用域）缓存，只在订阅更新、覆写改动或切换生效订阅时重算。
- 之后照常执行 overlay、`restore_security_settings` 和控制面清理，所以脚本改不了 dns/tun/mode/控制面，这一点和桌面不同，契约里要登记。

**四、契约 §26 追加（只追加）**
```
listOverrides() -> [OverrideItem]
createOverride(name, content: String, global: Bool, profileIds: [String]) throws -> OverrideItem
addRemoteOverride(name, url, body) throws -> OverrideItem   // 平台拉取，规则同 §16.i
setOverrideContent(id, content) throws ; overrideContent(id) -> String
setOverrideEnabled(id, Bool) ; setOverrideScope(id, global, profileIds) ; reorderOverrides(ids) ; deleteOverride(id)
testOverride(id, subscriptionId) -> OverrideTestResult      // 试运行，不落盘
record OverrideTestResult { log: OverrideLog, diff: SubscriptionDiff }
overrideLogs() -> [OverrideLog]
exportOverrides() -> String ; importOverrides(json) throws -> UInt32   // 与桌面导出格式兼容
ErrorCode += override_invalid（语法或沙箱校验失败）
```
- 有写入的接口都返回 needsReload，按 §16.b 处理：失败回滚到旧的生效 body。
- v1 只支持 Js。PrismYaml 返回 override_invalid，以后再做。

**五、B/C/D 的 UX**
- 列表支持拖动排序、开关，并显示作用域（全局或指定订阅）。
- 编辑器用等宽字体，保存前调用 `testOverride`，显示日志和节点/规则增减。
- 支持从 URL、文件或剪贴板导入，以及导入桌面导出的 JSON。远程脚本显示更新时间。
- 失败的脚本标红，并显示"已跳过，其余照常"，不阻止连接。
- 首次启用远程脚本时提示"脚本可修改节点与规则"。

**六、风险**
- 内存：YAML→JSON→JS 对象会占配置大小数倍的内存，万级节点的订阅可能到几十 MB。移动端默认 32 MB 上限、3 秒超时，单个订阅总预算 10 秒，不开放调节。
- 超时：iOS 后台更新订阅（BGAppRefresh 约 30 秒）时要留余量，超时就保留旧的生效 body。interrupt handler 依赖步数计数，原生 utils 内部的耗时数不到，所以还要在宿主侧加墙钟检查。
- CI：bindgen 加 libclang，覆盖三端、四个以上 target，构建时间会变长。
- 和桌面的语义差异（脚本改不了 dns/tun，KV 不持久化）要写进 §16.f 的平台差异表。
