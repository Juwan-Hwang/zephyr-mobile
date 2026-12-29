# 3.0 多内核原型结论：mihomo + sing-box 同一 Go 产物（Refs #1，原 PR #358 `kernels-proto/FINDINGS.md`）

> 2026-12-29 从草稿 PR #358 移入（原型代码不合入，留在分支 `agent/a/multikernel-proto`）。文中 `kernels-proto/…` 路径都指该分支；正式实现见契约 §27 / §30、`mihomo-mobile/kernels/singbox.mod`、`patches/series`（`kernels=singbox`）与 CI `android-singbox`。§9 草案已落成契约 §27（v0.14），§8 的下一步大半已由 §27 / §29 / §30 完成，现状见 `README.md`。鸿蒙合并变体的构建结论见看板 #1 D 06:51 评论（可构建、+44.4 MiB、未真机验证，3.0 不上）。

> 归属：A。原型不进正式构建；数字全部来自 CI（`.github/workflows/kernels-proto.yml`，Go 1.27.5，2026-12-28 run 52341215733，提交 81495515）。
> 版本：mihomo **v1.19.35**、sing-box **v1.14.10**（`experimental/libbox`）、sing `v0.9.7-0.20261215065025`。

## 1. 结论

**可行，但有一个必须打的补丁。** 两个内核能放进同一个 Go 模块、同一个 c-shared（Android / 鸿蒙）或 c-archive（iOS）产物，
`zm_*` 与 `zs_*` 导出并列；Android/arm64 c-shared、iOS/arm64 c-archive、linux/arm64 纯 Go 三个目标都能编过，
`GOOS=android GOARCH=arm64 CGO_ENABLED=0 go vet` 通过。

- **不打补丁时合并产物一启动就 panic**：`panic: Reuse of exported var name: process_start_unix_time`
  （`github.com/sagernet/tailscale/tsweb/varz.init.0`）。mihomo（`with_gvisor && !no_tailscale`）链进 `metacubex/tailscale`，
  libbox 的 `native_shell_session.go` 无条件引 `protocol/tailscale/tailssh`（`with_gvisor` 即生效）链进 `sagernet/tailscale`，
  两个 fork 的同名包在 init 里 `expvar.Publish` 同一批名字。**去掉 sing-box 的 `with_tailscale` tag 无效**（CI 实测仍 panic）。
  c-shared 的 Go init 在 `dlopen` 时跑，所以 Android / 鸿蒙会在加载 .so 时崩（推断，未上真机；linux 可执行文件实测）。
- **修法**：构建期补丁 `kernels-proto/patch-expvar.sh`——把两个 tailscale fork 拷到临时目录，非测试文件里的
  `expvar.Publish(` / `expvar.NewInt(` 换成“已注册就跳过”的包内 helper，用 `-modfile` 副本 `-replace`（仓库 go.mod 不变，
  与 `mihomo-mobile/patches` 同一套路）。CI 输出：metacubex/tailscale 改 3 个文件、sagernet/tailscale 改 4 个。
  打补丁后 linux 冒烟全部退出码 0：版本号、mihomo 单独起停、sing-box 单独起停、`libbox.CheckConfig`、**同进程两内核同时起再停**。
- **体积代价比估算大**：Android/arm64 .so +43.2 MiB（APK 内压缩后约 +13.6 MiB），iOS .a +52.1 MiB，linux +39.1 MiB。
  原计划估的“每架构 +12–18 MB”只对 APK 压缩后的 Android 成立。iOS 是否超 PacketTunnel 50 MB 内存上限要 B 用 Instruments 实测，
  体积本身不是内存，但 Go 堆 + 两套代码页是风险。

**建议**：3.0 做 mihomo（默认）+ sing-box 可选，**先上 Android**（无 NE 内存上限、体积按 ABI 分包可接受）；
iOS 等 B 的内存实测再定；鸿蒙先只上 mihomo，sing-box 在 ohos 的编译 / TUN 由 D 验证（见 §6）。

## 2. 体积（-s -w -buildid= -trimpath，-checklinkname=0）

| 目标 | 只有 mihomo | mihomo + sing-box | 增量 |
|---|---|---|---|
| android/arm64 c-shared（NDK clang，16 KB 页） | 73 292 968 B（69.90 MiB） | 118 616 168 B（113.12 MiB） | +45 323 200 B（**+43.22 MiB**） |
| ↳ gzip -9（≈APK 内压缩后） | 24 236 040 B（23.11 MiB） | 38 537 402 B（36.75 MiB） | +14 301 362 B（**+13.64 MiB**） |
| ios/arm64 c-archive（.a，未经 App 链接器死代码消除，只作相对比较） | 83 953 480 B（80.06 MiB） | 138 606 392 B（132.19 MiB） | +54 652 912 B（**+52.12 MiB**） |
| linux/arm64 纯 Go 可执行文件 | 65 929 340 B（62.88 MiB） | 106 954 876 B（102.00 MiB） | +41 025 536 B（**+39.12 MiB**） |

- 补充：去掉 `with_tailscale`（run 52338100664）只省约 1.6 MiB（android 111.48 MiB、gzip 36.23 MiB；ios 130.68 MiB；linux 100.94 MiB），
  因为 libbox 仍无条件链进 sagernet/tailscale 的大部分。所以保留官方 libbox tags。
- 补丁对体积几乎无影响（android 打补丁前后都是 113.12 MiB）。
- “只有 mihomo”变体 = `-tags nosingbox,with_gvisor`，与正式 `tools/build-mihomo.sh` 同样的 ldflags，可作基线。

Android 导出（`llvm-nm -D --defined-only`）：`zm_version`、`zm_start`、`zm_stop`、`zs_version`、`zs_check`、`zs_start`、`zs_stop`。

## 3. 依赖冲突

### 3.1 两套 fork 并存（不冲突，但代码重复、补丁要打两遍）
metacubex/* 与 sagernet/* 是不同模块路径，MVS 不会合并，二者各编一份。同名 fork 对共 **15 对**：
`sing`、`sing-tun`、`sing-mux`、`sing-quic`、`sing-shadowsocks`、`sing-shadowsocks2`、`sing-vmess`、`gvisor`、`quic-go`、`wireguard-go`、
`tailscale`、`smux`、`bbolt`、`nftables`、`fswatch`。这是体积增量大的主因（两套 gvisor 网络栈、两套 quic-go、两套 tailscale）。

- 风险 1：**init 里的全局注册**（expvar、`flag`、prometheus、`http.DefaultServeMux`、`encoding/gob` 名字等）在同名 fork 间会撞。
  目前实测只撞了 tailscale 的 expvar（已用补丁解决）；升级任一内核后都要靠 CI 冒烟兜底。
- 风险 2：对 gvisor / sing-tun 的补丁要分别打到两个 fork（见 §6、§7）。

### 3.2 共享模块与 MVS 抬版本
两内核共同依赖 **51 个**模块，其中 `github.com/metacubex/utls v1.9.0-alpha.1` 两边钉同一版本（真正共用一份）。
MVS 选最高版本：**mihomo 要求的 27 个模块被抬高**（sing-box 被抬 5 个：netipx、ajg/form、brotli、go-iptables、lz4）。mihomo 侧被抬的：

| 模块 | mihomo v1.19.35 要求 | 合并后 |
|---|---|---|
| golang.org/x/sys | v0.30.0 | v0.49.0 |
| golang.org/x/net | v0.35.0 | v0.58.0 |
| golang.org/x/crypto | v0.33.0 | v0.55.0 |
| golang.org/x/{sync,text,time,term,mod,tools,exp} | v0.11 / 0.22 / 0.10 / 0.29 / 0.20 / 0.24 / 2024-09 | v0.22 / 0.41 / 0.15 / 0.45 / 0.38 / 0.48 / 2026-04 |
| github.com/sagernet/netlink | 2024-06-12 | 2026-11-25 |
| github.com/miekg/dns | v1.1.63 | v1.1.72 |
| github.com/mdlayher/netlink / socket | v1.7.2 / v0.5.1 | v1.11.2 / v0.6.0 |
| github.com/jsimonetti/rtnetlink | v1.4.0 | v1.4.1 |
| github.com/insomniacslk/dhcp、u-root/uio | 2025-01 / 2023-02 | 2026-02 / 2024-02 |
| github.com/klauspost/compress、cpuid/v2 | v1.17.9 / v2.2.6 | v1.19.1 / v2.3.0 |
| github.com/oschwald/maxminddb-golang | v1.12.0 | v1.13.1 |
| google.golang.org/protobuf | v1.34.2 | v1.36.11 |
| 其余：gofrs/uuid/v5、coder/websocket、fsnotify、go-cmp、pires/go-proxyproto、tailscale/hujson | | 小版本 |

风险：
- **mihomo 不是在这些版本上测试发布的**。x/sys、x/net、sagernet/netlink、mdlayher/netlink、miekg/dns 直接关系 TUN 建立、路由 / 规则下发、DNS 劫持；
  上真机必须回归 mihomo 的 TUN（Android VpnService fd、iOS utun、鸿蒙 VPN fd）、fake-ip、DNS。
- **mihomo 的 `replace google.golang.org/protobuf => github.com/metacubex/protobuf-go` 在依赖方不生效**（replace 只认主模块），
  合并后用的是上游 protobuf v1.36.11。正式构建若要保持 mihomo 行为，需在我们的主模块 go.mod 里显式加同样的 replace（需评估对 sing-box 侧 protobuf 使用方的影响）。
- 我们的补丁（`mihomo-mobile/patches`）是对 mihomo / metacubex 源码打的，版本被抬后要确认仍能干净打上（`check-patches` 已覆盖，需把合并模块也纳入）。

## 4. 构建 tags 与 ldflags
- mihomo：`with_gvisor`（与正式 libzmihomo 一致；`!no_tailscale` 时含 tailscale 出站）。
- sing-box：与 `cmd/internal/build_libbox` 的移动端 sharedTags 一致、**去掉 `with_naive_outbound`**（需要 cronet 预编译库，体积巨大且 iOS/鸿蒙另算）：
  `with_gvisor,with_quic,with_wireguard,with_utls,with_clash_api,with_usbip,with_openvpn,with_openconnect,http2legacy,badlinkname,tfogo_checklinkname0,with_tailscale,ts_omit_*`（13 个 ts_omit，见 measure.sh）。
- `-ldflags -checklinkname=0`：sing-box（badlinkname / tfogo_checklinkname0）用 `//go:linkname` 拉 runtime / net 内部符号，Go 1.23+ 默认拒绝，必须关。
  **这对 mihomo 是新增的放松**，以后升 Go 版本时这些 linkname 可能静默失效，要把 Go 升级纳入双内核回归。
- 版本号：`-X github.com/sagernet/sing-box/constant.Version=…`、`-X github.com/metacubex/mihomo/constant.Version=…`。
- `CGO_ENABLED=0 go vet` 只能查 android/arm64；**ios 与 android/amd64 都要求 cgo 外部链接**，由带 cgo 的 android/ios 作业真编。
- 可选的 Xray 检查（`kernels-proto/xray-check/`，独立 go.mod）未进 CI：沙盒里 `go mod tidy` 100 秒内跑不完，没有 go.sum，留在工作区未提交。

## 5. 原型没覆盖的
- sing-box 只用了 `box.New` + libbox 注册表，**没接 `PlatformInterface`**（TUN fd、本地 DNS、网络监视、包管理、WIFI 状态）。正式实现应直接走
  libbox 的 `CommandServer` / `BoxService` + 平台回调，这也是 §7 的前提。
- 没测内存（RSS / NE 上限），没上真机，没跑 TUN 流量。

## 6. 鸿蒙（OHOS）待确认
1. **sagernet/gvisor 需要同样的 fstat 补丁**：`sagernet/gvisor@v0.0.0-20260727.0-sing-box-mod.1` 的 `pkg/tcpip/link/fdbased/endpoint.go`
   `IsSocketFD` 与 metacubex/gvisor 完全相同（Fstat 失败直接报错），而 sing-tun linux gvisor 栈正是走 `fdbased.New`。
   鸿蒙系统 VPN 给的 TUN fd 不允许 fstat，所以 `gvisor-fstat-tun.patch` 要在 `series` 里再加一行打到 `github.com/sagernet/gvisor`（ohos）。
2. **静态 TLS 检查**：go-patch go1.27.3 的 ohos arm64 c-shared 走 TLSDESC；合并后 .so 更大、cgo 依赖更多（sing-box 的 tfo-go / badlinkname），
   需 D 确认合并产物仍无 `R_AARCH64_TLS_TPREL` 等静态 TLS 重定位、能被 ArkTS 进程 `dlopen`（与 libzmihomo 当前的检查相同）。
3. sing-box 的 linkname（`-checklinkname=0`）在 go-patch 工具链上是否仍成立；`GOOS=openharmony` 下 sing-box 有无缺 build tag 的文件（它只认 `android`/`linux`）。
4. sing-tun 在鸿蒙走 linux 路径还是 android 路径（`C.IsAndroid` 判定），影响 §7 的包管理行为。

## 7. Android 包规则补丁在 sing-tun 侧的对应
- mihomo 的问题（契约 §21）是 `buildAndroidRules` 无条件读 `/data/system/packages.xml`，所以有 `android-package-rules.patch`。
- sing-box v1.14.10：`route/network.go` 只在 `C.IsAndroid && platformInterface == nil` 时创建 sing-tun `PackageManager`，**且 `Start()` 失败只记 Warn、不让 TUN 失败**；
  有 `PlatformInterface` 时包信息由平台（Java `PackageManager`）提供，不碰 packages.xml。`protocol/tun/inbound.go` 的 `BuildAndroidRules` 用的是这个 manager。
- 结论：**sing-box 侧不需要等价补丁，前提是正式实现接 libbox 的 `PlatformInterface`**（C 在 VpnService 里实现 `packageManager` 相关回调）。
  若沿用原型这种不接平台的启动方式，`include_package` / `exclude_package` 会因读不到包列表而静默失效（只有 Warn），要在 core 生成配置时禁止写这两项。

## 8. 下一步
1. A：把 `zs_*` 合进 `mihomo-mobile`（同一模块、同一产物），`patch-expvar.sh` 的改法转成 `mihomo-mobile/patches/tailscale-expvar-once.patch`，
   在 `series` 里对 `github.com/metacubex/tailscale`、`github.com/sagernet/tailscale` 各一行（android/ios/ohos 都打——注意 iOS 目前“不打任何补丁”的约定要改）；
   `gvisor-fstat-tun.patch` 加 `github.com/sagernet/gvisor` 一行（ohos）；主模块加 protobuf replace（评估后）。
2. A：CI 冒烟进正式 core 作业（合并产物在 linux 上做 init + 双内核起停），升级任一内核时必须过；加体积预算（Android gzip 后、iOS .a）。
3. A：core-mobile 引桌面 `zephyr-kernel` crate（feature `singbox`），canonical → sing-box JSON 渲染、caps 降级、内核选择。
4. B：PacketTunnel 内存实测（两内核链进后空载 / 大订阅 RSS），决定 iOS 是否上 sing-box。
5. C：VpnService 接 `zs_*`，实现 libbox `PlatformInterface`；ABI 分包。
6. D：§6 的 1–4。

## 9. 契约 §27「内核选择」草案（待 A 落到 `contract/zephyr-engine.md`，只追加）
- **C 导出**（同一库，`zm_*` 旁并列）：`zs_version() -> char*`、`zs_check(const char* json) -> char*`（空串 = 通过，否则错误文本）、
  `zs_start(const char* json, int tun_fd) -> char*`、`zs_stop()`、`zs_set_platform(...)`（平台回调注册，形状对齐 libbox `PlatformInterface`，后续细化）。
  同一时刻只允许一个内核在跑：`zs_start` 在 mihomo 运行时返回 `E??: another kernel is running`，反之亦然。
- **core-mobile**：设置项 `kernel: "mihomo" | "singbox"`（默认 mihomo）；`build_runtime_config` 按内核输出 mihomo YAML 或 sing-box JSON（经 `zephyr-kernel` 渲染），
  返回值带 `kernel` 字段，平台据此调 `zm_start` 或 `zs_start`；caps 表决定 UI 上哪些功能在 sing-box 下灰显（脚本覆写、部分规则类型等）。
- **平台**：只按 `kernel` 分派，不自己拼配置；切换内核 = 停当前内核 → 用新配置启动另一个。
- **错误码**：新增“内核不支持该配置项”“另一个内核正在运行”两项（编号落契约时再定）。

## 附：复现
```
kernels-proto/measure.sh vet|linux|android|ios     # 默认打 patch-expvar 补丁；NO_PATCH=1 复现 panic
```
结果写到 `kernels-proto/out/summary-<子命令>.md`，同时打印到作业日志并追加到 job summary。
