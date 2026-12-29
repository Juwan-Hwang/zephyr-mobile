import {
  CommandSuggestion, ConnectionInfo, ConnectionState, ConnectionTrace, ErrorCode, ExitChange, ImportItem,
  ImportPayload, ImportSource, LatencyUpdate, LogLevel, LogLine, NodeDetail, NodeFunnel, NodeId, NodeIndex, NodePage,
  NodeFilterPreview, NodeQueryResult, NodeSummary, OverrideScriptRun, PolicyGroup, ProxyMode, RuleStats, RuleTrace,
  ScanProgress, Scene, SceneFailoverNotice, SceneSource, UnlockResult, UnlockSpec, UnlockTicket,
  Settings, StorageInfo, Subscription, SubscriptionDiff, SubscriptionsSummary, TraceTarget, TrafficSample,
  UsageSummary, ZephyrErrorInfo
} from './Model';
import { EventStream, StateStream } from './Stream';

/**
 * 契约错误：UI 按 code 本地化，message 只进日志（§0.5、§16.b）。
 * 用 class 而不是接口，便于 `e instanceof ZephyrError` 区分平台异常（BusinessError）。
 */
export class ZephyrError extends Error {
  code: ErrorCode;

  constructor(code: ErrorCode, message?: string) {
    super(message ?? code);
    this.name = 'ZephyrError';
    this.code = code;
  }

  toInfo(): ZephyrErrorInfo {
    const info: ZephyrErrorInfo = { code: this.code, message: this.message };
    return info;
  }

  /** 任意异常 → 契约错误；非契约异常一律 internal（§16.b①）。 */
  static from(e: Object | undefined): ZephyrError {
    if (e instanceof ZephyrError) {
      return e;
    }
    if (e instanceof Error) {
      return new ZephyrError(ErrorCode.INTERNAL, e.message);
    }
    return new ZephyrError(ErrorCode.INTERNAL, String(e));
  }
}

/**
 * UI 与核心之间唯一的接缝（contract/zephyr-engine.md），对照 Android `ZephyrEngine.kt`、iOS `ZephyrEngine` 协议。
 * - 列表一律“计数 + 索引 + 分页”，从不返回全量节点 / 规则。
 * - 异步一律 Promise；流见 Stream.ets（StateStream 订阅即回放当前值）。
 * - 三个实现：MockEngine（纯 ArkTS，按 mock-spec 确定性生成）、NativeEngine（经 core-ohos NAPI，M1 起核心部分已接，运行中内核部分仍是桩，见 docs/M1-native-engine.md）、
 *   以后的 RustMockEngine（core-ohos 导出 Rust mock，TODO，见 engine/native/NativeEngine.ets）。
 */
export interface ZephyrEngine {
  /** 'mock' | 'native'，仅用于诊断与 README 里说的“仅界面”提示。 */
  readonly kind: string;

  // 1. 连接（平台层先启动 VPN 扩展，再调 connect）
  connectionState(): StateStream<ConnectionState>;
  connect(): Promise<void>;
  disconnect(): Promise<void>;
  /** 平台层（VPN 扩展）连接失败时回写，让 UI 显示失败原因（Android reportConnectFailure 的等价物）。 */
  reportConnectFailure(error: ZephyrError): void;
  setMode(mode: ProxyMode): Promise<void>;
  previewGlobalChange(nodeId: NodeId): Promise<ExitChange>;
  setGlobalNode(id: NodeId): Promise<ExitChange>;

  // 2. 流量
  traffic(): EventStream<TrafficSample>;
  recentTraffic(seconds: number): Promise<TrafficSample[]>;
  usageToday(): Promise<UsageSummary>;

  // 3. 场景
  scenes(): StateStream<Scene[]>;
  sceneCandidates(sceneId: string, region?: string): Promise<NodeSummary[]>;
  previewSceneChange(sceneId: string, nodeId: NodeId): Promise<ExitChange>;
  applySceneChange(sceneId: string, nodeId: NodeId): Promise<void>;
  /** 场景出口探测事件（U8）：UI 只在前台且已连接时订阅。 */
  sceneFailovers(): EventStream<SceneFailoverNotice>;
  retestScene(sceneId: string): Promise<Scene>;
  scanProgress(): StateStream<ScanProgress | undefined>;
  nodeFunnel(maxAgeMs: number, thresholdMs: number): Promise<NodeFunnel | undefined>;
  /** §19.a 场景漏斗（首页场景卡迷你漏斗）：范围 = 当前节点所在地区 + §15.h 过滤；未选节点全 0；undefined = 取不到（行只显示文字）。 */
  sceneFunnel(sceneId: string, maxAgeMs: number, thresholdMs: number): Promise<NodeFunnel | undefined>;
  setSceneSource(sceneId: string, source: SceneSource): Promise<NodeSummary | undefined>;
  setSceneException(sceneId: string, appId: string, nodeId?: NodeId): Promise<void>;
  /** §15.h：预览“只用 4K 节点”；平台据此出确认卡（poolMatching == 0 时禁用）。 */
  previewSceneNodeFilter(sceneId: string, filter: string): Promise<NodeFilterPreview>;
  /** §15.h：持久化过滤（undefined 清除）；从不主动切走当前节点。poolMatching == 0 时抛 rule_input_invalid。 */
  setSceneNodeFilter(sceneId: string, filter: string | undefined): Promise<void>;

  // 4. 策略组（v1 UI 不展示，由场景取代；接口保留，见设计规范 §3）
  policyGroups(): StateStream<PolicyGroup[]>;
  groupMembers(group: string, offset: number, limit: number): Promise<NodePage>;
  selectInGroup(group: string, nodeId: NodeId): Promise<void>;
  testGroup(group: string): Promise<void>;

  // 5. 节点库
  nodeIndex(): Promise<NodeIndex>;
  queryNodes(query: string): Promise<NodeQueryResult>;
  nodeRows(token: number, offset: number, limit: number): Promise<NodePage>;
  node(id: NodeId): Promise<NodeDetail>;
  testLatency(ids: NodeId[]): Promise<void>;
  latencyUpdates(): EventStream<LatencyUpdate[]>;

  // 5b. 解锁检测（§24）：只对库里的节点（id ≥ 0）。
  /** 能不能跑（core 带 unlock、本进程 libzmihomo 带探测监听）；false → 节点详情不显示面板。 */
  unlockAvailable(): Promise<boolean>;
  /** 全部检测项，按展示顺序（§24.b unlockCatalog）。 */
  unlockCatalog(): Promise<UnlockSpec[]>;
  /** 最近一次结果（超过 Unlocks.MAX_AGE_MS 不显示）；没有 → []。 */
  unlockResults(id: NodeId): Promise<UnlockResult[]>;
  /**
   * §24.c：unlockProbeDefinition → 本进程探测监听 → UnlockRunner.run（后台线程）→ recordUnlock（ids 非空先并入旧结果）→ finally 关监听。
   * ticket.cancel() 取消进行中的检测（抛 cancelled，不保存）。
   */
  runUnlock(id: NodeId, ids: string[], ticket: UnlockTicket): Promise<UnlockResult[]>;

  // 6. 规则
  ruleStats(): Promise<RuleStats>;
  testRule(input: string): Promise<RuleTrace>;

  // 7. 订阅
  subscriptions(): StateStream<Subscription[]>;
  subscriptionsSummary(): Promise<SubscriptionsSummary>;
  importSubscription(source: ImportSource, payload: string): Promise<Subscription>;
  parseImportPayload(payload: string): ImportPayload;
  importItem(source: ImportSource, item: ImportItem): Promise<Subscription>;
  previewUpdate(id: string): Promise<SubscriptionDiff>;
  updateSubscription(id: string): Promise<SubscriptionDiff>;
  updateAll(): Promise<SubscriptionDiff[]>;
  deleteSubscription(id: string): Promise<void>;
  /**
   * §22.a：设为生效订阅——移到列表第一位（其余相对顺序不变）并返回新列表；生效订阅 = 列表第一个，平台不另存 id。
   * 隧道运行中且顺序变了 → 用新的第一个订阅重写运行配置并热加载。不存在 → subscription_not_found。
   */
  setActiveSubscription(id: string): Promise<Subscription[]>;
  /** §23.c：该订阅里被运行配置原样保留的解析 / 嗅探键名（不含取值）；不存在 → subscription_not_found。 */
  runtimeConfigNotes(subscriptionId: string): Promise<string[]>;
  // §26 订阅覆写脚本（每订阅一段 JS）。Mock 没有脚本引擎：入口隐藏。
  /** §26.b `overrideScriptSupported()`：false → 隐藏「覆写脚本」入口。同步、不抛。 */
  overrideScriptSupported(): boolean;
  /** 当前脚本源码；没有 → undefined。 */
  overrideScript(subscriptionId: string): Promise<string | undefined>;
  /** 最近一次物化的执行记录（ok = false：最近一次更新时脚本被跳过，§26.c）；没有脚本 → undefined。 */
  overrideScriptStatus(subscriptionId: string): Promise<OverrideScriptRun | undefined>;
  /**
   * 设置（空白 / undefined = 清除，返回 undefined）并对原始正文执行。脚本失败什么都不改，抛 override_invalid
   * （OverrideScripts.kindFromMessage 读类别）。隧道运行中按 §16.b③ 重载；重载失败 undoOverrideScript 回滚后抛原错误。
   */
  setOverrideScript(subscriptionId: string, source: string | undefined): Promise<OverrideScriptRun | undefined>;
  /**
   * §26.b / §26.g `testOverrideScript`：对订阅当前的原始正文试运行 source，什么都不保存。编辑器每次保存前先调它
   * （「先试运行再保存」），显示日志、被恢复的键、节点 / 规则变化。脚本失败返回 ok = false；只有拿不到样本
   * （拉取失败、本地配置没有缓存正文）才抛（OverrideScripts.testFailure 读提示种类）。
   */
  testOverrideScript(subscriptionId: string, source: string): Promise<OverrideScriptRun>;

  /** §22.b：首页折叠「错误详情」显示前的脱敏（折叠空白、URL 去凭据 / 路径 / token、截断 240 字）。同步、不抛。 */
  redactDiagnostic(text: string): string;

  // 8. 连接、日志、设置
  activeConnections(): EventStream<ConnectionInfo[]>;
  closeConnection(id: string): Promise<void>;
  closeAll(): Promise<void>;
  recentHosts(limit: number): EventStream<ConnectionInfo[]>;
  connectionTrace(host: string): Promise<ConnectionTrace>;
  overrideHost(host: string, target: TraceTarget, sceneId: string | undefined, persistent: boolean): Promise<void>;
  /** 日志按 minLevel 过滤由调用方做（同一条流可被多个页面以不同级别订阅）。 */
  logs(): EventStream<LogLine>;
  /** §16.h：日志页选 debug 时 setLogLevel('debug')，离开时回 info。 */
  setLogLevel(level: LogLevel): Promise<void>;
  settings(): StateStream<Settings>;
  updateSettings(patch: Settings): Promise<void>;
  /**
   * 启动时回放落盘的设置（SettingsStore.restore）：同 updateSettings 设好当前值与运行默认值，但**不是**用户改动——
   * 不批量改写各订阅的自动更新间隔（§16.c 只在用户改全局值时改写），不重载。
   */
  restoreSettings(saved: Settings): Promise<void>;
  storage(): Promise<StorageInfo>;
  /** §16.g①：本地代理凭据 "zephyr:<24 位>"。 */
  localProxyCredential(): Promise<string>;
  resetLocalProxyCredential(): Promise<string>;

  // 9. 命令（§16.d：v1 可选）
  commandSuggestions(input: string): Promise<CommandSuggestion[]>;
}
