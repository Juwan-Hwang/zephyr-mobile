# 3.0 新增界面文案定稿（§24 / §26 / §27 / §28）

定稿：A，2026-12-29，仓库所有者授权（「文案也你自己定，按照谷歌苹果那种大厂的风格走」「有些其实直接跟主仓库走就行了」）。
来源：桌面 Zephyr `apps/desktop/src/i18n.js`（44e89020）；C（Android）、D（鸿蒙）、B（iOS 占位）在 #1 的提议。

## 规则

1. **桌面已有的说法，直接跟桌面走**（zh / en 都用桌面原文；en 大小写按平台惯例，Android / 鸿蒙句首大写，iOS 标题按 HIG）。下表「来源」列写了对应的桌面 key。
2. 桌面没有的，按 Apple HIG / Material 的界面文字习惯：日常说法、不用工程术语；按钮用动词，标题用名词短语；标签不加句号，完整句子加句号；弯撇号 `’`。
3. 已在 glossary 里的词（覆写、节点、超时等）沿用 glossary。
4. 其余 12 种语言：桌面有该 key 的，直接用桌面对应语言的译文；没有的，按新 zh / en 翻译并与 glossary 一致。
5. key 以 Android 为准，iOS / 鸿蒙按语义映射到本端键。

## §24 解锁检测

| key | zh | en | 来源 |
|---|---|---|---|
| unlock_title | 解锁检测 | Unlock check | 桌面 unlockTitle |
| unlock_run | 检测 | Check | 桌面 unlockEntryStart |
| unlock_rerun | 重新检测 | Check again | 桌面 unlockRerun |
| unlock_stop | 停止 | Stop | 桌面 unlockStop |
| unlock_running | 检测中 | Checking | 桌面 unlockStateRunning |
| unlock_none | 还没有检测 | Not checked yet | 桌面 unlockEmptyTitle |
| unlock_failed | 检测失败 | Check failed | 桌面 unlockStateFailed |
| unlock_group_ai | AI 对话 | AI chat | 桌面 unlockGroupChat |
| unlock_group_streaming | 流媒体 | Streaming | 桌面 unlockGroupStream |
| unlock_available | 可用 | Available | 桌面 unlockOutcomeOk |
| unlock_restricted | 官方拒绝 | Refused | 桌面 unlockOutcomeDenied |
| unlock_partial | 有限制 | Limited | 桌面 unlockLimited |
| unlock_undetermined | 待定 | Undetermined | 桌面 unlockOutcomePending |
| unlock_inferred | 推断 | Inferred | 桌面 unlockBasisInferred |
| unlock_rule_stale | 检测规则可能已过时 | Check rules may be out of date | 新 |
| unlock_reason_originals | 仅自制剧 | Originals only | 桌面 unlockOutcomeOriginals |
| unlock_reason_timeout | 超时 | Timed out | 桌面 unlockPendingTimeout |
| unlock_reason_blocked | 人机验证拦截 | Bot challenge | 桌面 unlockPendingChallenge |
| unlock_reason_network | 连接失败 | Could not connect | 桌面 unlockPendingNetwork |
| unlock_show_details | 显示详情 | Show details | 新 |
| unlock_hide_details | 收起详情 | Hide details | 新 |
| unlock_entry_title | 检测 AI 与流媒体解锁 | Check AI & streaming | 桌面 unlockEntryIdle（12-30 补，B #397） |
| unlock_entry_count | %d 项服务 | %d services | 桌面 unlockEntryIdleHint（复数各端按本地规则；iOS 用 stringsdict / xcstrings plural） |
| unlock_needs_connection | 连接后可检测 | Connect to check | 新（12-30 补） |
| unlock_pending_note | 人机验证、WAF 拦截、限流和网络错误都不说明地区。稍后再试，或换个节点检测。 | Bot challenges, WAF blocks, rate limits and network errors say nothing about region. Check again later or from another node. | 桌面 unlockPendingExplain |

`unlock_entry_title`、`unlock_entry_count`、`unlock_pending_note` 的其余 12 种语言直接取桌面同名 key。`unlock_needs_connection` 桌面没有，译文定为：
ja 接続するとチェックできます · ko 연결 후 검사할 수 있습니다 · ru Подключитесь, чтобы проверить · es Conéctate para comprobar · fa برای بررسی متصل شوید · tk Barlamak üçin birikiň · my စစ်ဆေးရန် ချိတ်ဆက်ပါ · ar اتصل لإجراء الفحص · ur جانچنے کے لیے کنیکٹ کریں · sw Unganisha ili ukague · tr Denetlemek için bağlanın · vi Kết nối để kiểm tra

**服务 Logo**：与桌面一致，使用各服务官方 Logo。文件与来源见 `contract/unlock-logos/`（从桌面 `apps/desktop/src/ui/unlock/logos/` 原样复制，`SOURCES.md` 一并带上；`services.json` 是服务 id → 浅色 / 深色文件与 `fit` 的映射）。各端按 `fit` 绘制（`bare` 不加底板，Netflix 不得放进容器），加载失败时回退到 `mark` 字母 + `hue`。THIRD_PARTY_NOTICES 注明这些是各自所有者的商标、仅作名义性使用、无关联，且不受本仓库 MIT 许可覆盖。

## §26 覆写脚本

| key | zh | en | 来源 |
|---|---|---|---|
| subs_swipe_script | 脚本 | Script | 新 |
| subs_script_title | 覆写脚本 | Override script | 桌面 overrideTitle |
| subs_script_save | 保存 | Save | 桌面 overrideSave |
| subs_script_clear | 移除脚本 | Remove script | 新 |
| subs_script_hint | 脚本可以修改此订阅的节点和规则。 | Scripts can change this subscription’s nodes and rules. | 新 |
| subs_script_saved | 已保存 | Saved | 桌面 overrideSavedOnly |
| subs_script_cleared | 已移除脚本 | Script removed | 新 |
| subs_script_skipped_short | 上次应用失败 | Last run failed | 桌面 overrideLastFailed |
| subs_script_skipped | 上次应用失败，已使用订阅原始内容。 | Last run failed. Using the subscription as is. | 桌面 overrideLastFailed + 新 |
| subs_script_last_error | 查看日志 | View log | 桌面 overrideViewLog |
| subs_script_save_failed | 脚本执行失败 | Script failed | 桌面 overrideRunFailed |
| subs_script_save_failed_reason | 上次应用失败：%1$s | Last run failed: %1$s | 桌面 overrideLastFailedDetail |
| subs_script_err_syntax | 语法错误 | Syntax error | 新 |
| subs_script_err_runtime | 运行时出错 | Error while running | 新 |
| subs_script_err_timeout | 运行时间超过 3 秒 | Took longer than 3 seconds | 新 |
| subs_script_err_memory | 内存用量超过 32 MB | Used more than 32 MB of memory | 新 |
| subs_script_err_bad_return | main 未返回配置对象 | main didn’t return a config object | 新 |
| subs_script_err_rejected | 使用了不允许的函数 | Uses a function that isn’t allowed | 新 |
| subs_script_err_too_large | 脚本或配置过大 | Script or config is too large | 新 |
| subs_script_err_invalid_output | 结果中没有可用的节点 | No usable nodes in the result | 新 |
| subs_script_err_unsupported | 此版本不支持脚本 | Scripts aren’t supported in this version | 新 |
| subs_script_test | 试运行 | Test run | 新 |
| subs_script_test_ok | 试运行成功 | Test passed | 新 |
| subs_script_test_failed | 试运行失败：%1$s | Test failed: %1$s | 新 |
| subs_script_test_no_sample | 无法载入订阅内容 | Couldn’t load the subscription | 新 |
| subs_script_test_diff | 节点 +%1$s −%2$s · 规则变更 %3$s | Nodes +%1$s −%2$s · Rules changed %3$s | 新 |
| subs_script_test_duration | 耗时 %1$s ms | Took %1$s ms | 桌面 overrideDuration |
| subs_script_test_ignored | 以下设置未应用：%1$s | Not applied: %1$s | 新 |
| subs_script_test_logs | 脚本日志 | Script log | 新 |

## §27 内核

| key | zh | en | 来源 |
|---|---|---|---|
| settings_kernel | 内核 | Core | 桌面 restartCore 等用词 |
| settings_kernel_hint | 更改后将重新连接。 | Changing this reconnects. | 新 |
| settings_kernel_unavailable（glossary `kernel.unavailable_fallback`） | 此设备不支持 %1$s，已改用 %2$s。 | %1$s isn’t available on this device. Using %2$s instead. | 新 |
| kernel_failure_unsupported | 部分节点需要 mihomo | Some nodes require mihomo | 新 |
| kernel_failure_unavailable | 此设备不支持所选内核 | The selected core isn’t available on this device | 新 |
| kernel_use_mihomo | 改用 mihomo 连接 | Connect with mihomo | 新 |
| kernel_node_unsupported | 当前内核不支持 | Not supported by current core | 新 |

仓库许可证保持 MIT。sing-box 与已随 App 分发的 mihomo 同为 GPL-3.0，按同一口径随 App 发布（公开对应源码、附许可全文、App 名称与宣传不用 sing-box 名称）；选项名写 `sing-box` 属于事实性指称。发布时间取决于渲染器（等桌面 `crates/kernel` 进 Zephyr main）与 iOS 内存实测，不再受许可阻塞。

## §28 WebRTC 防泄漏

| key | zh | en | 来源 |
|---|---|---|---|
| settings_webrtc_proxy | WebRTC 防泄漏 | WebRTC leak protection | 桌面 webrtcLeakProtection |
| settings_webrtc_proxy_hint | 规则模式下让 STUN 请求走代理，网页无法借此获取你的真实 IP。部分语音或视频通话可能受影响。 | In Rule mode, sends STUN requests through the proxy so websites can’t see your real IP. Some voice or video calls may be affected. | 新（桌面说明提到需开启 TUN，手机始终是 TUN，故改写） |
