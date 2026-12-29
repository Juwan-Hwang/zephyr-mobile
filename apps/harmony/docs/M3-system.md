# M3 系统集成（#241）

被杀重连、常驻通知、分应用代理、服务卡片四项。本页给后来的人看：每项怎么做的、为什么这样做、哪些只能在真机上确认。

## 1. 被杀重连

- 契约依据：§16.a⑤、§17.b⑤（鸿蒙列）。`onDemand` 开着时，如果隧道被系统停掉、进程被杀或进程重启，而上次状态是“已连接且不是手动断开”，就自动重连。
- 状态全部落在文件里，见 `vpn/StartIntent.ets`。
  - `start-intent.json`：`active` 表示应该连着，`onDemand` 是 M3 新加的字段。
  - `status.json`：扩展运行时每 10 s 重写一次，`at` 字段就是心跳。
  - `reconnect.json`：重连计数。
- 判定逻辑在 `vpn/Reconnect.ets`，纯逻辑，有 node 测试 `cases/reconnect.mjs`：
  - 状态是 RUNNING 但心跳超过 45 s 没更新，就当作扩展已被杀。被杀时 `onDestroy` 不会运行，状态会一直停在 running。
  - 状态是 IDLE 或 STOPPING，但意图仍是 active，说明扩展被系统停掉了，同样重连。
  - 第一次立即重连。之后每次失败依次冷却 15 s、30 s、60 s，并且 10 分钟内最多重连 5 次。连接稳定 60 s 后计数清零。
  - 以下情况不重试，等用户自己处理：订阅不存在或无效、内核不支持或不可用、报错以 `geodata missing:` 开头、VPN 授权被拒，以及用户手动连接时就失败（这时不在重连序列里）。
- 两处会执行重连：
  - UI 进程（`ConnectionCoordinator.checkReconnect`）：状态变化和回到前台时检查，按现有意图调用 `VpnController.resume()` 重拉扩展，generation 不变。
  - 看门狗 `watchdog/ZephyrWatchdogAbility`（type 为 workScheduler），在 UI 进程已被回收时兜底。它注册两个任务：一个 2 小时的循环任务；一个一次性的链式任务，每次运行时按情况重排下一次——隧道健康时 10 分钟后，刚重拉过时 2 分钟后，冷却中时等到可以再试。
  - 注意：`earliestStartTime` 是相对现在的延迟毫秒数，不是时间戳。参考实现 HarmonyOS-sing-box 的 F34-1 就踩过这个坑。
- 如果 UI 发现扩展已经在运行而引擎显示未连接（冷启动后，或看门狗已经拉起扩展），直接接管：调用 `engine.connect`，不再启动一次扩展。

## 2. 常驻通知（`app/KeepAlive.ets`、`app/OngoingNotice.ets`）

- 依据官方 FAQ“应用切换到后台后 VPN 功能保活”：连接期间，UI 进程申请 dataTransfer 类型的长时任务。这需要 `KEEP_BACKGROUND_RUNNING` 权限（system_grant，不需要 ACL），并在 EntryAbility 上声明 `backgroundModes: ["dataTransfer"]`。
- 系统要求至少每 10 分钟更新一次这条通知，否则会撤销长时任务（参考实现 F34-4）。因此：
  - 每 60 s 用同一个 notificationId 重新 publish 一次通知，模板用 downloadTemplate + SYSTEM_LIVE_VIEW（typeCode 8），每次换一个进度值。
  - 每 5 分钟调用一次 `updateBackgroundRunning` 续期。
- 通知文案与 Android 一致：标题 Zephyr；正文是速率，格式如 “2.8 MB/s ↓ · 194 KB/s ↑”；附带线路信息；按钮“断开连接”算用户手动断开。
- 长时任务被取消时：只有原因是 USER_CANCEL_REMOVE_NOTIFICATION（用户划掉了通知）才视为用户不要了。其他原因都在 15 s 后重新申请，最多 3 次。
- 实况窗（Live View Kit，对应 iOS 的实时活动）按 §17.c 仍然不做。上面用到的系统实况窗样式只是长时任务通知的载体。

## 3. 分应用代理（`app/PerAppProxy.ets`、`pages/PerAppPage.ets`）

- 这是鸿蒙平台扩展。Android 的 `excludedApps` 属于契约外扩展（E14），v1 没有入口。按 §21.c，分应用只走系统 VPN API，不写进 mihomo 的 tun 配置。
- 三种模式：
  - 关闭：不分应用。
  - 仅所选应用走代理：使用 `trustedApplications`。名单为空时按“关闭”处理。
  - 所选应用不走代理：使用 `blockedApplications`，名单为本 App 加上所选应用。
- 改动需要重新连接才生效。数据存在 preferences 的 `per_app_v1` 键下，不放进核心 Settings。连接时把名单写进意图；被杀重连时沿用意图里的名单。
- 普通应用拿不到已安装应用列表，因为 getAllBundleInfo 是系统接口。添加应用有两种方式：
  - 系统应用选择器 `antifraudPicker.selectFraudApp`：需要受限权限 `ohos.permission.USE_FRAUD_APP_PICKER`（ACL）。本构建没有声明这个权限，调用失败时页面隐藏这个入口。
  - 手动输入包名。

## 4. 服务卡片

- 2×2 和 2×4 两种尺寸在 M1-19 已完成：显示状态，带连接 / 断开按钮。按钮通过 router 交给 EntryAbility 执行，卡片上的断开算手动断开。
- M3 新增两点：
  - 重连过程中卡片显示“连接中…”。
  - 扩展确认隧道在运行、而快照仍是“未连接”时，把快照改成已连接（`CardSnapshots.running`）。

## 待真机验证

- 扩展进程被杀时 `onDestroy` 确实不运行；看门狗在 UI 进程被回收后，不在前台也能拉起扩展。
- 在系统实况窗样式的通知上加按钮能否发布成功。代码先带按钮发布，失败时去掉按钮再发一次。
- App 在后台超过 10 分钟后，长时任务不被系统撤销。
- `trustedApplications` 与 `blockedApplications` 在设备上的实际效果，以及两份名单不同时下发是否正确。
- 系统应用选择器：需要申请 ACL 之后才能测试。
