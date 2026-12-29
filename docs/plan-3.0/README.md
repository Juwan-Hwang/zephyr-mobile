# 追平桌面 + 3.0 计划（A，2026-12-28）

背景：手机端自 11 月底基本停滞；桌面已到 v2.6.5，并在 `feat/multi-kernel-phase0` 上做 3.0 多内核。用户目标：**桌面 3.0 发布时手机版同步上架**。本目录是 A 的调研结论与分工，契约条目随各 PR 只追加。

## 状态表（2026-12-29 更新，A）
| 契约 | 内容 | 核心 / 构建（A） | iOS（B） | Android（C） | 鸿蒙（D） |
|---|---|---|---|---|---|
| §24 v0.12 | 解锁检测 | ✅ #354（`zm_probe_listener_open/close`） | ✅ 节点详情面板 | ✅ #373 | 未开始 |
| §25 v0.12 | 规则模式 DNS 防泄漏 + JSON 订阅 | ✅ #356 | 核心生效（§25 传 kernelHome） | 核心生效 | ✅ #367 |
| §26 v0.13 | 订阅覆写脚本 | ✅ #361（ohos 默认关） | ✅ | ✅ #372 | 默认关 |
| §27 v0.14 | 内核选择 + 合并构建第一步 | ✅ #363（`--with-singbox`、CI `android-singbox`） | 未开始 | ✅ #370（暂无 sing-box 选项） | 3.0 只上 mihomo |
| §28 v0.15 | WebRTC 防泄漏 | ✅ #364 | ✅ | ✅ #371 | ✅ #367 |
| §29 v0.16 | 后台订阅更新按需重载 | ✅ #365 | ✅ 9e472876 | ✅ #368 | ✅ #367（§29.c） |
| §30 v0.17 | sing-box 平台回调 `zs_set_platform` | ✅ #366 | 未开始 | ✅ #374 | 方案已出（D 06:51），3.x |

**仍未完成**
- sing-box 渲染器（`runtimeConfigFor(kernel = singbox)` / `singboxRendererAvailable()`，§27.e）：**阻塞于桌面 `crates/kernel` 进入 Zephyr 公开仓库 main**，之后升子模块再接；在此之前各端都不显示 sing-box 选项。
- iOS 上 sing-box：**阻塞于 B 的 PacketTunnel 内存实测**（合并 .a +52 MiB）。
- sing-box 合并变体能否随 App 分发（GPL-3.0-or-later + 名称条款，§27.g）：**等用户做许可决定**。
- 文案（§24 / §26 / §27 / §28）：已定稿，见 `contract/i18n/copy-3.0.md`（2026-12-29，所有者授权 A 定）；各端对齐。
- 鸿蒙 sing-box（3.x）：A 侧 series 加 `ohos`、`tunName()` 兜底、CI `ohos-singbox`；D 侧 C 回调与网卡推送；需真机。

## 0. 现状（截至 2026-12-28）
- core / CI：main 全绿；mihomo v1.19.35；#347 把 vendor/zephyr 升到 v2.6.4（uniffi 0.33）。
- iOS（B）：最后提交 11-26。欠 §23.a 默认 fallback 改空、§23.c 日志行、`floating-bar-dark` 备用参考图、`requiresObjCLinking: false`；真机清单 R P0-4 / P1-7 未测。
- Android（C）：最后提交 11-27。代码基本齐，缺 keystore、R8 正式包验证、真机回归、D7 评估。
- 鸿蒙（D）：#246 draft、CI 绿，M0–M4 未勾；napi 核心（M2）、VPN 通路（M1）未接；AGC 云调试连不上真机。
- 等用户：签名材料（D2 / D5 / D6、iOS 证书与 ASC Key）、D4。

## 1. 优先级与里程碑
| 批次 | 内容 | 设计 |
|---|---|---|
| P0（本周） | vendor v2.6.4（#347）；DNS 防泄漏移植；B 补齐 §23 与 CI 两项；D 合 #246 并开始 M2 | 本文 §2 |
| P1 | 解锁检测（AI / 流媒体）；订阅 JSON 格式与 `<<` 继承修复 | `unlock.md`（契约 §24）、本文 §2 |
| P1 | 脚本覆写（Prism 0.3.1 / QuickJS） | `script-override.md`（契约 §26） |
| P2 | 3.0 多内核：mihomo + sing-box 同库原型 ✅（#358）→ 契约 §27 + 构建变体第一步（进行中）→ 平台接入；Xray 3.1 或先 Android | 本文 §3、契约 §27 |
| 持续 | 真机回归、发布流水线（等 secrets） | release.md |

## 2. 桌面 v2.6.x 应用层改动（不随子模块带来，需移植）
| 变更 | 桌面提交 | 需要做什么 | 归属 | 优先级 |
|---|---|---|---|---|
| 规则模式 DNS 分流防泄漏：境外 DoH 升为 nameserver + `respect-rules`，`nameserver-policy` 补 `geosite:cn/private` → 国内 `#DIRECT`（无 geosite 用后缀），补 `proxy-server-nameserver` / `direct-nameserver`，删 fallback / fallback-filter | 92b2d229、01be1ed6（`runtime_dns.rs`） | 把纯函数移植进 `core-mobile/src/runtime_config.rs`；契约 §25 写触发条件与 §23.a 的关系 | A | P0 |
| `respect-rules` 无 `proxy-server-nameserver` 时补上 | 01be1ed6 | 同上 | A | P1 |
| WebRTC 防泄漏（STUN 3478/19302 前插规则，默认关） | 92b2d229 | 核心 `webrtcProtection` + 契约 §16.c 设置项；三端开关 | A；B/C/D | P2 |
| `<<` 继承的 `dns.fallback` 删不掉 | ff196c57 | `build_runtime_config_with` 调 `copy_inherited_mappings` / `null_out_inherited` | A | P2 |
| JSON 格式 Clash 订阅（BPB Panel 等） | ee823f6c、5f90f3f1 | `normalize_body` 先试 `parse_json_clash_config` | A | P1 |
| 订阅自动更新后配置变化即静默热重载 | f157078f | 三端核对自动更新后是否调 `reloadConfig` | B/C/D | P2 |

## 3. 3.0 多内核可行性（结论：可以，范围收窄）
- 手机不能运行下载的内核（iOS 2.5.2、Android W^X、鸿蒙同），所有内核必须编进 App；一个进程只能有一个 Go 运行时 → mihomo / sing-box（libbox）/ Xray（libXray）必须在 `mihomo-mobile` 同一 Go 模块里编成一个库，导出 `zs_*` / `zx_*` 与 `zm_*` 并列。
- 3.0 建议：mihomo（默认）+ sing-box，用户可选。Xray 3.1，或先只上 Android（VpnService 无 50 MB 上限）。鸿蒙先只上 mihomo 亦可。
- 可复用桌面 `crates/kernel`（纯同步、无 I/O）：canonical、render、caps、selection、subscription、`singbox/*`、`xray/render`、control 协议层；不复用 launch / dist / extension / recovery / probe 与 crates/service。需等分支合入 main 后升子模块。
- 风险（先做原型验证）：metacubex 与 sagernet 的 sing / gvisor / quic-go 共同依赖版本冲突；包体积每架构约 +12–18 MB（估算）；iOS NE 内存余量；sing-box 名称条款要写进许可声明；两内核语义差异需按 caps 降级显示。
- **状态（2026-12-29）**：
  - 原型完成（PR #358，草稿不合，结论见 [`multikernel-findings.md`](multikernel-findings.md)，原 `kernels-proto/FINDINGS.md`）：mihomo v1.19.35 + sing-box v1.14.10 libbox 同一 c-shared / c-archive 可行，前提是两个 tailscale fork 的 expvar 补丁；Android gzip 后 +13.6 MiB，iOS .a +52 MiB（未经链接器裁剪）。结论：**先 Android；iOS 等 PacketTunnel 内存实测；鸿蒙 3.0 只上 mihomo**。
  - 契约 §27（v0.14）：内核 id / 选择持久化、能力矩阵、`zs_*` C ABI、clash_api 控制面映射、`runtimeConfigFor`、不支持节点处理、错误码、构建变体。
  - 正式构建第一步（与 §27 同一 PR）：`mihomo-mobile` 内 `zs_*`（默认构建为桩，`--with-singbox` / `ZEPHYR_KERNELS=mihomo,singbox` 才编进 sing-box）、`kernels/singbox.mod`、`patches/series` 的 `kernels=singbox` 两行、CI `android-singbox`（非阻塞：补丁、linux 双内核冒烟、arm64 体积 / 16 MiB 压缩预算）。默认构建不变。
  - 下一步：A——`zs_set_platform`（libbox PlatformInterface，TUN fd、包管理）与 `zs_*` 日志；等桌面 `crates/kernel` 合进 Zephyr main 后升子模块、core-mobile 接 `singbox::render`、实现 `runtimeConfigFor` / `kernelCaps`；sing-box 许可登记。B——内存实测。C——VpnService 分派、`MihomoClient` TCP 传输、ABI 分包、合并变体真机回归。D——§6 的 ohos 验证（只出结论）。
- 分工：A 原型（一周内给结论）+ core-mobile 引 `zephyr-kernel`（feature singbox）+ 契约 §27「内核选择」 + CI 体积预算；B PacketTunnel 按内核分派、设置页内核切换、Instruments 内存实测；C VpnService 接 `zs_*`、ABI 分包；D napi 转发、sing-box 在 ohos 的编译验证。
