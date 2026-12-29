import {
  CommandSuggestion, ConnectionInfo, ConnectionState, ConnectionStatus, ConnectionTrace, ErrorCode, ExitChange,
  ImportItem, ImportPayload, ImportPayloadKind, ImportSource, LATENCY_TIMEOUT, LatencyUpdate, LayerKind, LogLevel, LogLine,
  NodeDetail, NodeFilterPreview, NodeFunnel, NodeId, NodeIndex, NodePage, NodeQueryResult, NodeSummary, PolicyGroup,
  OverrideScriptLog, OverrideScriptRun, OverrideScripts, ProxyMode, ProbeListener, UnlockBasis, UnlockCategory,
  UnlockEvidence, UnlockResult, UnlockSpec, UnlockTicket, UnlockVerdict, Unlocks, RegionSection, RuleLayer, RuleStats, RuleTrace, ScanProgress, Scene, SceneException, SceneFailoverNotice,
  SceneKind, SceneSource, ServiceHealth, Settings, StorageInfo, Subscription, SubscriptionDiff, SubscriptionsSummary,
  TraceOverride, TraceTarget, TrafficSample, UsageSummary, copySettings, defaultSettings, GroupType, logLevelRank
} from '../Model';
import { EventStream, StateStream } from '../Stream';
import { Diagnostics } from '../Diagnostics';
import { ZephyrEngine, ZephyrError } from '../ZephyrEngine';
import { CoreCall, CoreErrors } from '../CoreErrors';
import { ImportPayloadError, ImportPayloads } from '../mock/ImportPayloads';
import { MockCatalog } from '../mock/MockCatalog';
import { MockCommands } from '../mock/MockFixtures';
import { statfs } from '@kit.CoreFileKit';
import { CoreBindings, coreDirOf } from './CoreBindings';
import { FetchedBody, FetchOptions, FetchProxy, FetchTransport, SubscriptionFetch } from './SubscriptionFetch';
import { LiveNames, PendingReload } from './LiveNames';
import { ScriptSamples } from './ScriptSamples';
import { PingResult, PingTarget, TcpPinger } from './TcpPinger';
import {
  KernelLogLine, KernelLogTail, LiveStore, RateSample, TrafficHistory, UsageLedger, UsageState
} from '../../vpn/LiveChannel';
import { LocalProxyCredentials } from '../../vpn/LocalProxyCredentials';
import { SessionOverrideItem } from '../../vpn/SessionOverrides';
import { Mihomo, MihomoNative } from '../../vpn/MihomoNative';
import type {
  ConnectionInfo as CoreConnectionInfo, ExitChange as CoreExitChange, FetchedSubscription, GroupMember,
  GroupType as CoreGroupType, HostActivity, HostOverride, HostTrace, LatencySample, PolicyGroup as CorePolicyGroup, TcpTarget, LayerKind as CoreLayerKind, MihomoClient, MobileCore,
  NodeFunnel as CoreNodeFunnel, NodeRow, OverrideScriptLog as CoreOverrideScriptLog,
  OverrideScriptRun as CoreOverrideScriptRun, ProxyMode as CoreProxyMode, RegionSection as CoreRegionSection,
  Scene as CoreScene, SceneApply, SceneKind as CoreSceneKind, SceneNodeFilter as CoreSceneNodeFilter,
  SceneSource as CoreSceneSource, Subscription as CoreSubscription, SubscriptionDiff as CoreSubscriptionDiff,
  TraceTarget as CoreTraceTarget, UnlockBasis as CoreUnlockBasis, UnlockCategory as CoreUnlockCategory,
  UnlockEvidence as CoreUnlockEvidence, UnlockResult as CoreUnlockResult, UnlockSpec as CoreUnlockSpec,
  UnlockSurface as CoreUnlockSurface, UnlockVerdict as CoreUnlockVerdict
} from 'libcore_ohos.so';

/**
 * 平台层注入（AppServices）：mihomo 在 VPN 扩展进程里，热重载与意图改写经 VpnController 的跨进程文件（LiveChannel）。
 */
export interface RuntimeHooks {
  /** 扩展正在起（VPN STARTING）：此时的重载排队，连上后补一次（§16.b③ 连接中）。 */
  starting(): boolean;
  /** 扩展已在跑或正在起（含 UI 重启后从持久状态恢复的 RUNNING）：此时订阅拉取不得直连（§17.d）。 */
  tunnelUp(): boolean;
  /** 扩展在跑时改写意图的热生效字段（模式 / DNS / 本地代理），下次启动与重载都按新值。 */
  amend(settings: Settings, mode: ProxyMode): void;
  /** 已连接：请扩展重建运行配置并 zm_reload；true = reload 了，false = onlyIfChanged 且配置没变。失败抛 ZephyrError。 */
  reload(onlyIfChanged: boolean): Promise<boolean>;
  /** 会话级主机例外的当前全集（核心不落盘，扩展重新打开核心后按它补上）。 */
  setSessionOverrides(items: SessionOverrideItem[]): void;
  /** 停掉扩展（删光订阅后隧道没有可用配置）。 */
  stop(): Promise<void>;
}

/** 自动更新间隔回滚用：订阅 id + 原小时数。 */
/** fetchAndInstall 的结果：核心收下的正文与 diff。 */
interface InstalledBody {
  diff: SubscriptionDiff;
  body: string;
}

class SubHours {
  id: string;
  hours: number;

  constructor(id: string, hours: number) {
    this.id = id;
    this.hours = hours;
  }
}

/** UI 进程里给已连接测速用的 mihomo（zm_url_test 不依赖 zm_start，§14.w）；加载不了 → undefined。 */
export type UrlTesterLoader = () => Promise<MihomoNative | undefined>;

/**
 * 经 core-ohos NAPI（libcore_ohos.so，M2 全量转发）的真实引擎，对照 Android core-engine CoreEngine.kt。
 *
 * 已下沉到核心：订阅（导入 / 拉取更新 / 预览 / 删除 / 设为生效 / runtimeConfigNotes）、节点库（索引 / 查询 / 分页 + 缓存延迟 /
 * 详情）、场景（列表 / 候选 / 预览与切换 / 来源 / 例外 / 4K 过滤 / 漏斗）、规则（统计 / 测试）、全局出口、覆写、
 * redactDiagnostic、parseImportPayload、storage、测速有效期。错误一律经 CoreErrors（契约 §16.b①）。
 *
 * 运行中内核（mihomo 在 VPN 扩展进程里）：
 * - 经 MihomoClient（controller unix socket，filesDir/mihomo/ctl.sock）：策略组 / 组成员 / 选择 / 测组、活动连接、最近主机、
 *   连接轨迹、关连接、模式、日志级别。
 * - 经扩展写的文件（vpn/LiveChannel.ets）：流量（live.json）、今日用量 + 最近速率（usage.json）、日志（kernel-log.jsonl）。
 * - 测速（§14.u / §14.w）：未连接 TCP 握手；已连接本进程 zm_url_test（App 自身不走隧道），加载不了内核时退回握手。
 * - 热重载（§16.b③）：needsReload 的场景 / 全局 / 覆写 / 例外 / 来源 / 过滤、订阅更新（E33，配置没变不重载）、生效订阅、
 *   设置热生效字段（E15）、本地代理换密码 → RuntimeHooks.reload；已连接时失败回滚核心改动并抛错，连接中排队，未连接不做。
 * - 本地代理凭据：LocalProxyCredentials（Asset）。
 * 见 docs/M1-native-engine.md。
 *
 * 用 NativeEngine.create(filesDir) 构造：动态 import CoreOhos.ets，.so 缺失时所有下沉调用抛 core_crashed
 * （"libcore_ohos.so not packaged"），而不是在模块加载阶段崩溃。
 */
export class NativeEngine implements ZephyrEngine {
  readonly kind: string = 'native';
  /** create() 时 .so 的加载结果，仅诊断用（未加载为空串）。 */
  readonly coreVersion: string;
  /** 核心数据目录（filesDir/core），VPN 扩展进程打开同一个目录生成运行配置。 */
  readonly coreDir: string;
  /** mihomo external-controller socket（VPN 扩展的 TunBridges.controllerSocket 同一路径）。 */
  private readonly controllerSocket: string;
  private bindings: CoreBindings | undefined;
  private core: MobileCore | undefined;
  private mihomo: MihomoClient | undefined = undefined;
  private clock: () => number = () => Date.now();
  /** queryNodes 的 token → 查询串，StaleToken 时按 §5 用原查询重查一次。 */
  private queries: Map<number, string> = new Map<number, string>();
  private remapped: Map<number, number> = new Map<number, number>();

  private connection: StateStream<ConnectionState>;
  private sceneState: StateStream<Scene[]> = new StateStream<Scene[]>([]);
  private scan: StateStream<ScanProgress | undefined> = new StateStream<ScanProgress | undefined>(undefined);
  private groups: StateStream<PolicyGroup[]> = new StateStream<PolicyGroup[]>([]);
  private subs: StateStream<Subscription[]> = new StateStream<Subscription[]>([]);
  private settingsState: StateStream<Settings> = new StateStream<Settings>(defaultSettings());
  private trafficEvents: EventStream<TrafficSample> = new EventStream<TrafficSample>();
  /** M3 接核心探测事件前不发任何通知。 */
  private failoverEvents: EventStream<SceneFailoverNotice> = new EventStream<SceneFailoverNotice>();
  private latencyEvents: EventStream<LatencyUpdate[]> = new EventStream<LatencyUpdate[]>();
  private connEvents: EventStream<ConnectionInfo[]> = new EventStream<ConnectionInfo[]>();
  private hostEvents: EventStream<ConnectionInfo[]> = new EventStream<ConnectionInfo[]>();
  private logEvents: EventStream<LogLine> = new EventStream<LogLine>();

  private readonly filesDir: string;
  private liveStore: LiveStore;
  /** §26.b 试运行样本：每订阅最近一次拉取 / 导入的原始正文。 */
  private samples: ScriptSamples;
  private history: TrafficHistory = new TrafficHistory(300);
  private logTail: KernelLogTail;
  private hooks: RuntimeHooks | undefined = undefined;
  /** 会话级（persistent=false）且不是 unchanged 的主机例外，与 UI 核心里的一致。 */
  private sessionOverrides: Map<string, SessionOverrideItem> = new Map<string, SessionOverrideItem>();
  private pending: PendingReload = new PendingReload();
  /** 连接中改过模式：连上后对 mihomo setMode 一次。 */
  private pendingMode: boolean = false;
  /** 连接中热切（不需重载）的场景 / 来源选择：组 → 成员，连上后 selectInGroup。 */
  private pendingSelects: Map<string, string> = new Map<string, string>();
  private names: Map<bigint, string> = new Map<bigint, string>();
  private credentials: LocalProxyCredentials | undefined = undefined;
  private urlTesterLoader: UrlTesterLoader = NativeEngine.loadUrlTester;
  private appVersion: string | undefined = undefined;
  private osVersion: string | undefined = undefined;
  private mihomoVersion: string | undefined = undefined;
  private mihomoVersionTried: boolean = false;
  private fetchTransport: FetchTransport | undefined = undefined;
  private hostLimit: number = 50;
  private lastTrafficAt: number = 0;
  private groupsKey: string = '';
  private trafficTimer: number = -1;
  private connTimer: number = -1;
  private hostTimer: number = -1;
  private logTimer: number = -1;
  private groupTimer: number = -1;
  /** 轮询节拍（测试可调小）。 */
  tickMs: number = 1000;

  private constructor(bindings: CoreBindings | undefined, core: MobileCore | undefined, coreVersion: string,
    filesDir: string) {
    this.bindings = bindings;
    this.core = core;
    this.coreVersion = coreVersion;
    this.coreDir = NativeEngine.coreDirOf(filesDir);
    this.controllerSocket = filesDir + '/mihomo/ctl.sock';
    this.filesDir = filesDir;
    this.liveStore = new LiveStore(filesDir);
    this.samples = new ScriptSamples(filesDir);
    this.logTail = new KernelLogTail(filesDir);
    this.wireStreams();
    const initial: ConnectionState = { status: ConnectionStatus.DISCONNECTED, mode: ProxyMode.RULE };
    // 重启后恢复核心里已存的全局出口，避免未连接时切全局看不到当前出口
    initial.globalNodeId = this.globalNodeId();
    this.connection = new StateStream<ConnectionState>(initial);
    if (core !== undefined) {
      this.applyTtl(this.settingsState.value);
      this.refreshSubs();
      this.refreshScenes();
    }
  }

  /** UI 与 VPN 扩展进程共用的核心目录。 */
  static coreDirOf(filesDir: string): string {
    return coreDirOf(filesDir);
  }

  /** filesDir：应用沙箱 filesDir。.so 缺失或 MobileCore 构造失败时仍返回实例（下沉调用再报错）。 */
  static async create(filesDir: string): Promise<NativeEngine> {
    let b: CoreBindings | undefined = undefined;
    try {
      const m = await import('./CoreOhos');
      b = m.coreBindings();
    } catch (e) {
      b = undefined;
    }
    if (b === undefined) {
      return new NativeEngine(undefined, undefined, '', filesDir);
    }
    let version = '';
    try {
      version = b.version();
      return new NativeEngine(b, b.openCore(NativeEngine.coreDirOf(filesDir)), version, filesDir);
    } catch (e) {
      // 核心目录打不开（权限 / 损坏）：保留绑定（纯函数仍可用），下沉调用报 core_crashed。
      return new NativeEngine(b, undefined, version, filesDir);
    }
  }

  /** 测试用：直接给绑定与核心（node 侧替身），不经动态 import。 */
  static withCore(bindings: CoreBindings | undefined, core: MobileCore | undefined, filesDir: string): NativeEngine {
    return new NativeEngine(bindings, core, bindings === undefined ? '' : 'test', filesDir);
  }

  get coreLoaded(): boolean {
    return this.core !== undefined;
  }

  // ── helpers ──────────────────────────────────────────────────────────────
  private requireCore(): MobileCore {
    if (this.core === undefined) {
      throw new ZephyrError(ErrorCode.CORE_CRASHED, 'libcore_ohos.so not packaged');
    }
    return this.core;
  }

  /** 同步核心调用：错误按 §16.b① 映射。 */
  private call<T>(call: CoreCall, f: (c: MobileCore) => T): T {
    const c = this.requireCore();
    try {
      return f(c);
    } catch (e) {
      throw CoreErrors.from(e as Object, call);
    }
  }

  /** 异步核心调用（Promise 由 tokio 阻塞线程池完成）。 */
  private async callAsync<T>(call: CoreCall, f: (c: MobileCore) => Promise<T>): Promise<T> {
    const c = this.requireCore();
    try {
      return await f(c);
    } catch (e) {
      throw CoreErrors.from(e as Object, call);
    }
  }

  private ttlMs(): number {
    return Math.max(1, this.settingsState.value.latencyTtlHours) * 3600000;
  }

  private applyTtl(s: Settings): void {
    const c = this.core;
    if (c === undefined) {
      return;
    }
    try {
      c.setLatencyTtlHours(Math.max(1, Math.floor(s.latencyTtlHours)));
    } catch (e) {
      // 越界值由 SettingsStore 先拦；这里失败只影响新鲜度窗口，不阻断设置。
    }
  }

  private refreshSubs(): Subscription[] {
    const c = this.core;
    if (c === undefined) {
      return this.subs.value;
    }
    try {
      const list = c.subscriptions().map((s: CoreSubscription) => NativeEngine.sub(s));
      this.subs.value = list;
      return list;
    } catch (e) {
      // 读失败保留上一份列表（Android issue #1 同理），不让流结束。
      return this.subs.value;
    }
  }

  private refreshScenes(): void {
    const c = this.core;
    if (c === undefined) {
      return;
    }
    try {
      this.sceneState.value = c.scenes(this.clock()).map((s: CoreScene) => NativeEngine.scene(s));
    } catch (e) {
      // 节点库未建立（还没有订阅）：场景为空。
      this.sceneState.value = [];
    }
  }

  private afterLibraryChange(): void {
    this.globalRegionId = undefined;
    this.globalRegion = undefined;
    this.queries.clear();
    this.remapped.clear();
    this.refreshSubs();
    this.refreshScenes();
  }

  private connected(): boolean {
    return this.connection.value.status === ConnectionStatus.CONNECTED;
  }

  /** 已连接时的 mihomo 控制口客户端；未连接 → undefined。 */
  private live(): MihomoClient | undefined {
    if (!this.connected() || this.bindings === undefined) {
      return undefined;
    }
    if (this.mihomo === undefined) {
      try {
        this.mihomo = this.bindings.mihomoClient(this.controllerSocket);
      } catch (e) {
        return undefined;
      }
    }
    return this.mihomo;
  }

  /** AppServices 注入（真机有 VpnController 时）；undefined = 没有扩展（预览器 / 测试），不重载。 */
  setRuntimeHooks(h: RuntimeHooks | undefined): void {
    this.hooks = h;
    // UI 进程里的核心刚打开，会话级例外是空的：文件同步清空（上次会话遗留的不能让扩展再补上）。
    this.sessionOverrides.clear();
    this.publishSessionOverrides();
  }

  private publishSessionOverrides(): void {
    const h = this.hooks;
    if (h === undefined) {
      return;
    }
    const items: SessionOverrideItem[] = [];
    this.sessionOverrides.forEach((v: SessionOverrideItem) => {
      items.push(v);
    });
    try {
      h.setSessionOverrides(items);
    } catch (e) {
      this.appLog(LogLevel.WARNING, 'session overrides publish failed: ' + ZephyrError.from(e as Object).message);
    }
  }

  /** 测试注入：凭据存储、UI 进程测速内核。 */
  setCredentialStore(c: LocalProxyCredentials): void {
    this.credentials = c;
  }

  setUrlTesterLoader(l: UrlTesterLoader): void {
    this.urlTesterLoader = l;
  }

  private creds(): LocalProxyCredentials {
    if (this.credentials === undefined) {
      this.credentials = LocalProxyCredentials.device();
    }
    return this.credentials;
  }

  private static tester: MihomoNative | undefined = undefined;
  private static testerTried: boolean = false;

  /** 默认：动态 import MihomoLoader 在本进程 dlopen libzmihomo.so（只试一次）。 */
  static async loadUrlTester(): Promise<MihomoNative | undefined> {
    if (!NativeEngine.testerTried) {
      NativeEngine.testerTried = true;
      try {
        const m = await import('../../vpn/MihomoLoader');
        await m.MihomoLoader.install();
        const n = Mihomo.get();
        NativeEngine.tester = n.available ? n : undefined;
      } catch (e) {
        NativeEngine.tester = undefined;
      }
    }
    return NativeEngine.tester;
  }

  // ── 热重载（§16.b③）──────────────────────────────────────────────────────
  /**
   * 未运行 → 不做（下次连接的配置自然带上）；连接中 → 排队（合并）；已连接 → 改写意图 + 扩展重载。
   * 写意图 / 请求失败按 §16.b① Io（storage_full / internal），zm_reload 失败 core_crashed。调用方失败时回滚。
   */
  private async reloadIfRunning(onlyIfChanged?: boolean): Promise<void> {
    const h = this.hooks;
    const only = onlyIfChanged === true;
    if (h === undefined) {
      return;
    }
    if (!this.connected()) {
      if (h.starting()) {
        this.pending.add(only);
      }
      return;
    }
    try {
      h.amend(this.settingsState.value, this.connection.value.mode);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
    await h.reload(only);
  }

  /** 连上之后补排队的重载（最多一次）；失败只记日志（同 Android flushPendingReload）。 */
  private async flushPendingReload(): Promise<void> {
    const only = this.pending.take(false);
    if (only === undefined) {
      return;
    }
    try {
      await this.reloadIfRunning(only);
    } catch (e) {
      this.appLog(LogLevel.WARNING, 'queued reload failed: ' + ZephyrError.from(e as Object).message);
    }
  }

  /** 先执行 reload；失败时 undo 恢复核心状态（§16.b③），刷新场景，再抛原错误。 */
  private async rollbackOnFailure(undo: () => void, reload: () => Promise<void>): Promise<void> {
    try {
      await reload();
    } catch (e) {
      try {
        undo();
      } catch (u) {
        this.appLog(LogLevel.WARNING, 'rollback failed: ' + ZephyrError.from(u as Object).message);
      }
      this.refreshScenes();
      throw e as Error;
    }
  }

  /** 引擎自己的日志行（只进日志页，不进内核日志文件）。 */
  private appLog(level: LogLevel, message: string): void {
    const l: LogLine = { at: this.clock(), level: level, message: message };
    this.logEvents.emit(l);
  }

  // ── 运行中数据的轮询（有订阅者且已连接时才跑）─────────────────────────
  private wireStreams(): void {
    this.trafficEvents.onActive = () => {
      this.trafficTimer = setInterval(() => this.pollTraffic(), this.tickMs);
    };
    this.trafficEvents.onIdle = () => {
      clearInterval(this.trafficTimer);
      this.trafficTimer = -1;
    };
    this.connEvents.onActive = () => {
      this.pollConnections();
      this.connTimer = setInterval(() => this.pollConnections(), this.tickMs);
    };
    this.connEvents.onIdle = () => {
      clearInterval(this.connTimer);
      this.connTimer = -1;
    };
    this.hostEvents.onActive = () => {
      this.pollHosts();
      this.hostTimer = setInterval(() => this.pollHosts(), this.tickMs);
    };
    this.hostEvents.onIdle = () => {
      clearInterval(this.hostTimer);
      this.hostTimer = -1;
    };
    this.logEvents.onActive = () => {
      this.pollLogs();
      this.logTimer = setInterval(() => this.pollLogs(), this.tickMs);
    };
    this.logEvents.onIdle = () => {
      clearInterval(this.logTimer);
      this.logTimer = -1;
    };
    this.groups.onActive = () => {
      this.pollGroups();
      this.groupTimer = setInterval(() => this.pollGroups(), this.tickMs * 3);
    };
    this.groups.onIdle = () => {
      clearInterval(this.groupTimer);
      this.groupTimer = -1;
    };
  }

  /** live.json 比这旧就不算“现在”的速率（扩展停了 / 被冻结）。 */
  static readonly LIVE_STALE_MS: number = 3000;

  pollTraffic(): void {
    if (!this.connected()) {
      return;
    }
    const t = this.liveStore.readTraffic();
    const now = this.clock();
    if (t === undefined || t.at <= this.lastTrafficAt || now - t.at > NativeEngine.LIVE_STALE_MS) {
      return;
    }
    this.lastTrafficAt = t.at;
    const r: RateSample = { at: t.at, upBps: t.upBps, downBps: t.downBps };
    this.history.record(r);
    const s: TrafficSample = { at: t.at, upBps: t.upBps, downBps: t.downBps };
    this.trafficEvents.emit(s);
  }

  private pollConnections(): void {
    const l = this.live();
    if (l === undefined) {
      return;
    }
    l.activeConnections(200).then((list: CoreConnectionInfo[]) => {
      if (this.connected()) {
        this.connEvents.emit(list.map((c: CoreConnectionInfo) => NativeEngine.conn(c)));
      }
    }).catch(() => {});
  }

  private pollHosts(): void {
    const l = this.live();
    if (l === undefined) {
      return;
    }
    l.recentHosts(Math.min(50, Math.max(0, this.hostLimit))).then((list: HostActivity[]) => {
      if (this.connected()) {
        this.hostEvents.emit(list.map((h: HostActivity) => NativeEngine.host(h)));
      }
    }).catch(() => {});
  }

  pollLogs(): void {
    let lines: KernelLogLine[] = [];
    try {
      lines = this.logTail.poll();
    } catch (e) {
      return;
    }
    for (const k of lines) {
      const l: LogLine = { at: k.t, level: NativeEngine.logLevel(k.l), message: k.m };
      this.logEvents.emit(l);
    }
  }

  private pollGroups(): void {
    const l = this.live();
    if (l === undefined) {
      if (this.groups.value.length > 0) {
        this.groupsKey = '';
        this.groups.value = [];
      }
      return;
    }
    l.policyGroups().then((gs: CorePolicyGroup[]) => {
      const list = gs.map((g: CorePolicyGroup) => NativeEngine.group(g));
      const key = JSON.stringify(list);
      if (key !== this.groupsKey) {
        this.groupsKey = key;
        this.groups.value = list;
      }
    }).catch(() => {});
  }

  static logLevel(s: string): LogLevel {
    const l = s.toLowerCase();
    if (l === 'debug') {
      return LogLevel.DEBUG;
    }
    if (l === 'warning' || l === 'warn') {
      return LogLevel.WARNING;
    }
    if (l === 'error' || l === 'fatal') {
      return LogLevel.ERROR;
    }
    return LogLevel.INFO;
  }

  static nodeName(n: string): string {
    return n === 'DIRECT' ? '直连' : n;
  }

  static conn(c: CoreConnectionInfo): ConnectionInfo {
    const out: ConnectionInfo = {
      id: c.id, host: c.host, app: c.app, scene: c.scene, node: NativeEngine.nodeName(c.node), upBytes: c.upBytes,
      downBytes: c.downBytes, startedAt: c.startedAt
    };
    return out;
  }

  /** 契约的“最近连接”行复用 ConnectionInfo：总字节放 downBytes（同 Android）。 */
  static host(h: HostActivity): ConnectionInfo {
    const out: ConnectionInfo = {
      id: h.host, host: h.host, scene: h.scene, node: NativeEngine.nodeName(h.node), upBytes: 0, downBytes: h.totalBytes,
      startedAt: h.lastSeenAt
    };
    return out;
  }

  static groupType(t: CoreGroupType): GroupType {
    switch (t) {
      case 'url_test':
        return GroupType.URL_TEST;
      case 'fallback':
        return GroupType.FALLBACK;
      case 'load_balance':
        return GroupType.LOAD_BALANCE;
      case 'relay':
        return GroupType.RELAY;
      default:
        return GroupType.SELECT;
    }
  }

  static group(g: CorePolicyGroup): PolicyGroup {
    const out: PolicyGroup = {
      name: g.name, type: NativeEngine.groupType(g.groupType), selected: g.selected, memberCount: g.memberCount,
      testedAt: g.testedAt
    };
    return out;
  }

  /** 运行中成员 → NodeSummary：负 id（LiveNames.idOf），记下 id → 名字供 selectInGroup / setGlobalNode。 */
  private summary(name: string, type: string | undefined, latency: number | null | undefined): NodeSummary {
    const id = LiveNames.idOf(name);
    this.names.set(id, name);
    if (name === 'DIRECT') {
      const d: NodeSummary = { id: id, name: '直连', region: 'CN', protocol: 'DIRECT' };
      return d;
    }
    const s: NodeSummary = {
      id: id, name: name, region: LiveNames.regionOf(name), protocol: type === undefined ? '' : type.toUpperCase(),
      latencyMs: NativeEngine.latency(latency)
    };
    return s;
  }

  // ── mapping（core-ohos 形状 → Model）───────────────────────────────────
  /** 契约 §0 规则 4：null = 未测；负数 = -1（超时）；≥ 0 原样（0 ms 是有效样本）。 */
  static latency(ms: number | null | undefined): number | undefined {
    if (ms === null || ms === undefined) {
      return undefined;
    }
    return ms < 0 ? LATENCY_TIMEOUT : ms;
  }

  static row(r: NodeRow, latencyMs?: number | null): NodeSummary {
    const s: NodeSummary = {
      id: r.id,
      name: r.name,
      region: r.region,
      city: r.city,
      carrier: r.carrier,
      tag: r.tag,
      protocol: r.protocol,
      multiplier: r.multiplier,
      latencyMs: NativeEngine.latency(latencyMs)
    };
    return s;
  }

  static unselected(): NodeSummary {
    const s: NodeSummary = { id: BigInt(-1), name: '', region: '', protocol: '' };
    return s;
  }

  static regionName(code: string): string {
    for (const g of MockCatalog.REGIONS) {
      if (g.code === code) {
        return g.name;
      }
    }
    return code;
  }

  static section(s: CoreRegionSection): RegionSection {
    const r: RegionSection = { region: s.region, name: NativeEngine.regionName(s.region), count: s.count, rowOffset: s.rowOffset };
    return r;
  }

  static sceneKind(k: CoreSceneKind): SceneKind {
    switch (k) {
      case 'ai':
        return SceneKind.AI;
      case 'video':
        return SceneKind.VIDEO;
      case 'other':
        return SceneKind.OTHER;
      default:
        return SceneKind.CUSTOM;
    }
  }

  static sceneSource(s: CoreSceneSource): SceneSource {
    switch (s) {
      case 'auto':
        return SceneSource.AUTO;
      case 'manual':
        return SceneSource.MANUAL;
      default:
        return SceneSource.SUBSCRIPTION_GROUP;
    }
  }

  static coreSceneSource(s: SceneSource): CoreSceneSource {
    switch (s) {
      case SceneSource.AUTO:
        return 'auto';
      case SceneSource.MANUAL:
        return 'manual';
      default:
        return 'subscription_group';
    }
  }

  /** §15.h：唯一允许值 'uhd'；其它值 → rule_input_invalid（UI 应先 preview）。 */
  static coreFilter(f: string): CoreSceneNodeFilter {
    if (f === 'uhd') {
      return 'uhd';
    }
    throw new ZephyrError(ErrorCode.RULE_INPUT_INVALID, 'unknown node filter: ' + f);
  }

  static coreMode(m: ProxyMode): CoreProxyMode {
    switch (m) {
      case ProxyMode.GLOBAL:
        return 'global';
      case ProxyMode.DIRECT:
        return 'direct';
      default:
        return 'rule';
    }
  }

  static traceTarget(t: CoreTraceTarget): TraceTarget {
    switch (t) {
      case 'direct':
        return TraceTarget.DIRECT;
      case 'scene':
        return TraceTarget.SCENE;
      default:
        return TraceTarget.UNCHANGED;
    }
  }

  static normHost(h: string): string {
    let x = h.trim().toLowerCase();
    while (x.endsWith('.')) {
      x = x.substring(0, x.length - 1);
    }
    return x;
  }

  /** 核心 hostOverride 返回最长后缀命中；只有主机完全相同才算这条主机自己的覆写。 */
  private exactOverride(host: string): HostOverride | null {
    try {
      const o = this.requireCore().hostOverride(host);
      if (o !== null && o !== undefined && NativeEngine.normHost(o.host) === NativeEngine.normHost(host)) {
        return o;
      }
    } catch (e) {
      return null;
    }
    return null;
  }

  static coreTarget(t: TraceTarget): CoreTraceTarget {
    switch (t) {
      case TraceTarget.DIRECT:
        return 'direct';
      case TraceTarget.SCENE:
        return 'scene';
      default:
        return 'unchanged';
    }
  }

  static layerKind(k: CoreLayerKind): LayerKind {
    switch (k) {
      case 'override':
        return LayerKind.OVERRIDE;
      case 'subscription':
        return LayerKind.SUBSCRIPTION;
      case 'domain':
        return LayerKind.DOMAIN;
      default:
        return LayerKind.IP;
    }
  }

  static scene(s: CoreScene): Scene {
    const exceptions: SceneException[] = [];
    for (const e of s.exceptions) {
      if (e.node !== undefined && e.node !== null) {
        const x: SceneException = { app: e.app, appId: e.appId, node: NativeEngine.row(e.node) };
        exceptions.push(x);
      }
    }
    const services: ServiceHealth[] = s.services.map((h) => {
      const v: ServiceHealth = { appId: h.appId, name: h.name, ok: h.ok, checkedAt: h.checkedAt };
      return v;
    });
    const sel = s.selected;
    const out: Scene = {
      id: s.id,
      kind: NativeEngine.sceneKind(s.kind),
      name: s.name,
      available: s.available,
      selected: sel !== undefined && sel !== null ? NativeEngine.row(sel, s.selectedLatencyMs) : NativeEngine.unselected(),
      exitIp: s.exitIp,
      source: NativeEngine.sceneSource(s.source),
      testedAt: s.testedAt,
      note: s.note,
      exceptions: exceptions,
      services: services,
      nodeFilter: s.nodeFilter
    };
    return out;
  }

  static exitChange(x: CoreExitChange): ExitChange {
    const out: ExitChange = {
      sceneId: x.sceneId,
      fromRegion: x.fromRegion ?? '',
      fromIp: x.fromIp,
      toRegion: x.toRegion,
      toIp: x.toIp,
      affectedApps: x.affectedApps.slice(),
      unchangedApps: x.unchangedApps.slice()
    };
    return out;
  }

  static diff(d: CoreSubscriptionDiff): SubscriptionDiff {
    const out: SubscriptionDiff = {
      addedNodes: d.addedNodes,
      removedNodes: d.removedNodes,
      ruleChanges: d.ruleChanges,
      overridesKept: d.overridesKept,
      scenesRetested: d.scenesRetested,
      contentChanged: d.contentChanged === true,
      isActive: d.isActive === true
    };
    return out;
  }

  static sub(s: CoreSubscription): Subscription {
    const last = s.lastDiff;
    const out: Subscription = {
      id: s.id,
      name: s.name,
      url: s.url,
      nodeCount: s.nodeCount,
      usedBytes: s.usedBytes,
      totalBytes: s.totalBytes,
      remainingBytes: s.remainingBytes,
      expiresAt: s.expiresAt,
      updatedAt: s.updatedAt,
      autoUpdateHours: s.autoUpdateHours,
      lastDiff: last !== undefined && last !== null ? NativeEngine.diff(last) : undefined
    };
    return out;
  }

  static funnel(f: CoreNodeFunnel): NodeFunnel {
    const out: NodeFunnel = {
      sourceCount: f.sourceCount,
      poolSize: f.poolSize,
      tested: f.tested,
      reachable: f.reachable,
      underThreshold: f.underThreshold,
      thresholdMs: f.thresholdMs
    };
    return out;
  }

  /** §16.i②：载荷与响应都没给名字时用 URL 的主机。 */
  static defaultName(url: string | undefined): string {
    if (url === undefined) {
      return '本地配置';
    }
    const m = url.trim().match(new RegExp('^[a-zA-Z][a-zA-Z0-9+.-]*://(?:[^@/?#]*@)?(\\[[^\\]]*\\]|[^:/?#]*)'));
    const host = m !== null && m.length > 1 ? m[1].replace(new RegExp('^\\[|\\]$', 'g'), '') : '';
    return host.length > 0 ? host : '新订阅';
  }

  // ── 1. 连接 ──────────────────────────────────────────────────────────────
  connectionState(): StateStream<ConnectionState> {
    return this.connection;
  }

  /**
   * 契约 §11：平台层已起好 VPN 扩展（mihomo 在扩展进程里按 runtimeConfig 启动）后才调。这里只校验有订阅
   * （§16.b②：没有 → subscription_not_found）并把状态记为已连接；内核本身的成败由扩展经 reportConnectFailure 回写。
   */
  async connect(): Promise<void> {
    this.requireCore();
    if (this.refreshSubs().length === 0) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_NOT_FOUND, 'no subscription');
    }
    const c: ConnectionState = {
      status: ConnectionStatus.CONNECTED,
      mode: this.connection.value.mode,
      since: this.clock(),
      globalNodeId: this.globalNodeId()
    };
    this.connection.value = c;
    this.lastTrafficAt = 0;
    this.history.clear();
    // §16.b③ 连接中排队的重载：连上后补一次。
    await this.flushPendingReload();
    await this.applyAfterConnect();
  }

  /**
   * 连上之后（排队的重载之后）：连接中改的模式与热切选择补到 mihomo；核心存着的全局出口一律 selectInGroup("GLOBAL", …)
   * ——配置只带上该节点，不会替内置 GLOBAL 组选中它，缓存的旧选择也立不起离线新选的出口（§14.w，HeyDeer #367）。
   * 失败只记日志；全局出口没选上时不把它显示成当前出口。
   */
  private async applyAfterConnect(): Promise<void> {
    const l = this.live();
    const mode = this.pendingMode;
    this.pendingMode = false;
    const selects = this.pendingSelects;
    this.pendingSelects = new Map<string, string>();
    if (l === undefined) {
      return;
    }
    if (mode) {
      try {
        await l.setMode(NativeEngine.coreMode(this.connection.value.mode));
      } catch (e) {
        this.appLog(LogLevel.WARNING, 'queued mode change failed: ' + CoreErrors.from(e as Object, CoreCall.OTHER).message);
      }
    }
    const groups: string[] = [];
    selects.forEach((member: string, group: string) => {
      groups.push(group);
    });
    for (const g of groups) {
      try {
        await l.selectInGroup(g, selects.get(g) as string);
      } catch (e) {
        this.appLog(LogLevel.WARNING, 'queued select failed: ' + g + ': ' + CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP).message);
      }
    }
    const gid = this.globalNodeId();
    if (gid === undefined) {
      return;
    }
    try {
      const a: SceneApply = this.requireCore().setGlobalNode(gid);
      await l.selectInGroup(a.group, a.member);
    } catch (e) {
      this.appLog(LogLevel.WARNING, 'global exit select failed: ' + CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP).message);
      this.setGlobalState(undefined);
    }
  }

  async disconnect(): Promise<void> {
    this.mihomo = undefined;
    this.pending.take(false);
    this.pendingMode = false;
    this.pendingSelects.clear();
    this.history.clear();
    if (this.groups.value.length > 0) {
      this.groupsKey = '';
      this.groups.value = [];
    }
    const c: ConnectionState = {
      status: ConnectionStatus.DISCONNECTED,
      mode: this.connection.value.mode,
      globalNodeId: this.connection.value.globalNodeId
    };
    this.connection.value = c;
  }

  reportConnectFailure(error: ZephyrError): void {
    this.mihomo = undefined;
    // 排队的重载属于没起来的那次连接；下次连接的配置本来就带上改动。
    this.pending.take(false);
    this.pendingMode = false;
    this.pendingSelects.clear();
    const c: ConnectionState = {
      status: ConnectionStatus.FAILED,
      mode: this.connection.value.mode,
      error: error.toInfo()
    };
    this.connection.value = c;
  }

  private globalNodeId(): NodeId | undefined {
    const c = this.core;
    if (c === undefined) {
      return undefined;
    }
    try {
      const g = c.globalNode();
      return g === null ? undefined : g;
    } catch (e) {
      return undefined;
    }
  }

  /** 已连接时热切 mihomo 模式（并改写意图，扩展重启 / 重载仍是这个模式）；未连接只记下，下次连接的 runtimeConfig 带上。 */
  async setMode(mode: ProxyMode): Promise<void> {
    const l = this.live();
    const h0 = this.hooks;
    if (l === undefined && h0 !== undefined && !this.connected() && h0.starting()) {
      // 连接中（HeyDeer #367）：扩展已按启动时的模式起配置；改写意图（重启 / 重载按新值），连上后再热切一次。
      try {
        h0.amend(this.settingsState.value, mode);
      } catch (e) {
        this.appLog(LogLevel.WARNING, 'intent amend failed: ' + ZephyrError.from(e as Object).message);
      }
      this.pendingMode = true;
    }
    if (l !== undefined) {
      try {
        await l.setMode(NativeEngine.coreMode(mode));
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.OTHER);
      }
      const h = this.hooks;
      if (h !== undefined) {
        try {
          h.amend(this.settingsState.value, mode);
        } catch (e) {
          this.appLog(LogLevel.WARNING, 'intent amend failed: ' + ZephyrError.from(e as Object).message);
        }
      }
    }
    const c: ConnectionState = {
      status: this.connection.value.status,
      mode: mode,
      since: this.connection.value.since,
      globalNodeId: this.connection.value.globalNodeId,
      network: this.connection.value.network,
      error: this.connection.value.error
    };
    this.connection.value = c;
  }

  async previewGlobalChange(nodeId: NodeId): Promise<ExitChange> {
    return NativeEngine.exitChange(this.call(CoreCall.NODE, (c: MobileCore) => c.previewGlobalChange(nodeId)));
  }

  /**
   * §14.w 全局出口：核心记下（运行中成员的负 id 先按名字换成库里的行）；已连接时 needsReload 先重载，然后**总是**
   * selectInGroup("GLOBAL", member)。失败回滚到原出口（§16.b③）。连接中 → 排队重载。
   */
  async setGlobalNode(id: NodeId): Promise<ExitChange> {
    if (id < BigInt(0)) {
      const name = this.names.get(id);
      if (name === undefined) {
        throw new ZephyrError(ErrorCode.NODE_NOT_FOUND, id.toString());
      }
      return this.setGlobalNode(await this.libraryIdOf(name));
    }
    const preview = await this.previewGlobalChange(id);
    const before = this.globalNodeId();
    const a: SceneApply = this.call(CoreCall.NODE, (c: MobileCore) => c.setGlobalNode(id));
    this.setGlobalState(id);
    const l = this.live();
    const back = before ?? (a.previous !== undefined && a.previous !== null ? a.previous : undefined);
    if (l === undefined) {
      await this.rollbackOnFailure(() => {
        this.restoreGlobalNode(back);
        this.setGlobalState(back);
      }, () => this.reloadIfRunning());
      return preview;
    }
    await this.rollbackOnFailure(() => {
      this.restoreGlobalNode(back);
      this.setGlobalState(back);
    }, async (): Promise<void> => {
      if (a.needsReload) {
        await this.reloadIfRunning();
      }
      try {
        await l.selectInGroup(a.group, a.member);
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP);
      }
    });
    return preview;
  }

  /** 回滚全局出口（#359）：有原节点写回；首次设置没有原节点 → clearGlobalNode，不留着新值。 */
  private restoreGlobalNode(back: NodeId | undefined): void {
    const c = this.requireCore();
    if (back !== undefined) {
      c.setGlobalNode(back);
    } else {
      c.clearGlobalNode();
    }
  }

  private setGlobalState(id: NodeId | undefined): void {
    const st: ConnectionState = {
      status: this.connection.value.status,
      mode: this.connection.value.mode,
      since: this.connection.value.since,
      globalNodeId: id,
      network: this.connection.value.network,
      error: this.connection.value.error
    };
    this.connection.value = st;
  }

  /** 运行中成员名 → 库里的行 id（名字完全一致）；没有 → node_not_found。 */
  private async libraryIdOf(name: string): Promise<NodeId> {
    const q = await this.queryNodes(name);
    if (q.total > 0) {
      const rows = (await this.nodeRows(q.token, 0, Math.min(500, q.total))).rows;
      const hit = rows.find((r: NodeSummary) => r.name === name);
      if (hit !== undefined) {
        return hit.id;
      }
    }
    throw new ZephyrError(ErrorCode.NODE_NOT_FOUND, name);
  }

  // ── 2. 流量（扩展 1 Hz 写 live.json / usage.json，见 vpn/LiveChannel.ets）────────────
  /** 有订阅者且已连接时每秒读 live.json；比 LIVE_STALE_MS 旧的不推（Release 不显示合成数字）。 */
  traffic(): EventStream<TrafficSample> {
    return this.trafficEvents;
  }

  /** #208：已连接时用扩展记下的最近速率 + 本进程刚读到的回填曲线；未连接为空。 */
  async recentTraffic(seconds: number): Promise<TrafficSample[]> {
    if (!this.connected()) {
      return [];
    }
    const h = new TrafficHistory(300);
    const f = this.liveStore.readUsage();
    if (f !== undefined) {
      h.replace(f.recent);
    }
    for (const x of this.history.all()) {
      h.record(x);
    }
    return h.recent(seconds, this.clock()).map((r: RateSample) => {
      const t: TrafficSample = { at: r.at, upBps: r.upBps, downBps: r.downBps };
      return t;
    });
  }

  static emptyUsage(): UsageSummary {
    const hourly: number[] = [];
    for (let i = 0; i < 24; i++) {
      hourly.push(0);
    }
    const u: UsageSummary = { todayBytes: 0, regionsToday: 0, onlineMillisToday: 0, hourly: hourly };
    return u;
  }

  /**
   * §2 / §14.w：扩展进程的账本（usage.json，≤ 5 s 旧）。账本空 = 今天还没用过（真实的 0，不是演示数字）。
   * regionsToday = 当前各场景 / 全局出口的不同地区数；fastestLatencyMs = 有效期内最快节点。
   */
  private globalRegionId: NodeId | undefined = undefined;
  private globalRegion: string | undefined = undefined;

  async usageToday(): Promise<UsageSummary> {
    const c = this.core;
    const f = this.liveStore.readUsage();
    if (c === undefined || f === undefined || f.ledger.lastAt === 0 && f.ledger.day.length === 0) {
      return NativeEngine.emptyUsage();
    }
    const now = this.clock();
    const u: UsageState = new UsageLedger(f.ledger).today(now);
    const regions: string[] = [];
    for (const sc of this.sceneState.value) {
      if (sc.selected.id >= BigInt(0) && sc.selected.region.length > 0 && regions.indexOf(sc.selected.region) < 0) {
        regions.push(sc.selected.region);
      }
    }
    const g = this.globalNodeId();
    if (g !== undefined) {
      try {
        // nodeDetail 要解析整份订阅：同一出口只查一次（首页 / 卡片频繁刷新用量，不在 UI 线程反复解析；HeyDeer #357）。
        let r = this.globalRegionId === g ? this.globalRegion : undefined;
        if (r === undefined) {
          r = c.nodeDetail(g).row.region;
          this.globalRegionId = g;
          this.globalRegion = r;
        }
        if (r.length > 0 && regions.indexOf(r) < 0) {
          regions.push(r);
        }
      } catch (e) {
        // 全局出口已不在库里：不计。
      }
    }
    let fastest: number | undefined = undefined;
    try {
      const top = c.fastestNodes('', 1, now, this.ttlMs());
      const ms = top.length > 0 ? top[0].latencyMs : null;
      fastest = ms !== null && ms !== undefined && ms >= 0 ? ms : undefined;
    } catch (e) {
      fastest = undefined;
    }
    const out: UsageSummary = {
      todayBytes: UsageLedger.total(u), regionsToday: regions.length, onlineMillisToday: u.onlineMs,
      fastestLatencyMs: fastest, hourly: u.hourly.slice()
    };
    return out;
  }

  // ── 3. 场景 ──────────────────────────────────────────────────────────────
  scenes(): StateStream<Scene[]> {
    return this.sceneState;
  }

  async sceneCandidates(sceneId: string, region?: string): Promise<NodeSummary[]> {
    const now = this.clock();
    const ranked = this.call(CoreCall.SCENE_CANDIDATES, (c: MobileCore) => c.sceneCandidates(sceneId, region, now));
    return ranked.map((r) => NativeEngine.row(r.row, r.latencyMs));
  }

  async previewSceneChange(sceneId: string, nodeId: NodeId): Promise<ExitChange> {
    return NativeEngine.exitChange(this.call(CoreCall.OTHER, (c: MobileCore) => c.previewSceneChange(sceneId, nodeId)));
  }

  /**
   * 核心记下选择；已连接：不需重载 → 热切（selectInGroup），需要 → 重载；失败回滚到 previous（§16.b③）。
   * 未连接不做；连接中排队。
   */
  async applySceneChange(sceneId: string, nodeId: NodeId): Promise<void> {
    const now = this.clock();
    const old = this.findScene(sceneId);
    const a = this.call(CoreCall.OTHER, (c: MobileCore) => c.applySceneChange(sceneId, nodeId, now));
    const undo = () => {
      this.restoreScene(sceneId, a.previous, old);
    };
    const l = this.live();
    if (l === undefined) {
      this.queueSelect(a);
      await this.rollbackOnFailure(undo, () => this.reloadIfRunning());
    } else if (!a.needsReload) {
      await this.rollbackOnFailure(undo, () => this.selectOn(l, a));
    } else {
      await this.rollbackOnFailure(undo, () => this.reloadIfRunning());
    }
    this.refreshScenes();
  }

  /**
   * 回滚场景（§16.b③）：有原节点 → 写回节点，再写回原来源（applySceneChange 会把来源改成 manual，HeyDeer #367）。
   * 首次选择（原来没有节点）→ clearSceneSelection 清回未选（#380），再写回原来源。
   */
  private restoreScene(sceneId: string, prev: bigint | null | undefined, old: CoreScene | undefined): void {
    const c = this.requireCore();
    if (prev !== undefined && prev !== null) {
      c.applySceneChange(sceneId, prev, this.clock());
    } else {
      c.clearSceneSelection(sceneId);
    }
    if (old !== undefined) {
      // Quiet：setSceneSource(Auto) 会立刻换到最优节点，回滚不该触发（#359）
      c.setSceneSourceQuiet(sceneId, old.source);
    }
  }

  /** 连接中（扩展已按旧选择起配置）的选择：连上后补 selectInGroup（排队的重载不改 mihomo 记住的选中项）。 */
  private queueSelect(a: SceneApply): void {
    const h = this.hooks;
    if (h !== undefined && !this.connected() && h.starting()) {
      this.pendingSelects.set(a.group, a.member);
    }
  }

  private async selectOn(l: MihomoClient, a: SceneApply): Promise<void> {
    try {
      await l.selectInGroup(a.group, a.member);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP);
    }
  }

  private findScene(sceneId: string): CoreScene | undefined {
    try {
      return this.requireCore().scenes(this.clock()).find((x: CoreScene) => x.id === sceneId);
    } catch (e) {
      return undefined;
    }
  }

  sceneFailovers(): EventStream<SceneFailoverNotice> {
    return this.failoverEvents;
  }

  /**
   * §15.d / §15.e（同 Android）：已连接时测场景所在组；同时按场景的 scanQuery 重测地区池（最多一批 512，64 个一组，
   * scanProgress 推 done/total；有效期内测过的跳过，未测的优先）。返回刷新后的场景。
   */
  async retestScene(sceneId: string): Promise<Scene> {
    const raw = this.findScene(sceneId);
    if (raw === undefined) {
      this.requireCore();
      throw new ZephyrError(ErrorCode.SCENE_NOT_FOUND, sceneId);
    }
    const jobs: Promise<void>[] = [];
    const l = this.live();
    if (l !== undefined) {
      jobs.push(l.testGroup(raw.group, NativeEngine.TEST_URL, 5000).then(() => {}).catch(() => {}));
    }
    if (raw.scanQuery.length > 0 && this.scan.value === undefined) {
      jobs.push(this.scanPool(raw.scanQuery));
    }
    await Promise.all(jobs);
    this.refreshScenes();
    const s = this.sceneState.value.find((x: Scene) => x.id === sceneId);
    if (s === undefined) {
      throw new ZephyrError(ErrorCode.SCENE_NOT_FOUND, sceneId);
    }
    return s;
  }

  private async scanPool(query: string): Promise<void> {
    let ids: bigint[] = [];
    try {
      ids = this.requireCore().scanTargets(query, 512, this.clock(), this.ttlMs());
    } catch (e) {
      ids = [];
    }
    if (ids.length === 0) {
      return;
    }
    let done = 0;
    const start: ScanProgress = { done: 0, total: ids.length };
    this.scan.value = start;
    try {
      for (let i = 0; i < ids.length; i += 64) {
        const chunk = ids.slice(i, i + 64);
        try {
          await this.testLatency(chunk);
        } catch (e) {
          // 单批失败不影响其余。
        }
        done += chunk.length;
        const p: ScanProgress = { done: done, total: ids.length };
        this.scan.value = p;
      }
    } finally {
      this.scan.value = undefined;
    }
  }

  static readonly TEST_URL: string = 'https://www.gstatic.com/generate_204';

  scanProgress(): StateStream<ScanProgress | undefined> {
    return this.scan;
  }

  /** 契约 §15.c：任何失败（节点库未建立等）→ undefined，行只显示文字。 */
  async nodeFunnel(maxAgeMs: number, thresholdMs: number): Promise<NodeFunnel | undefined> {
    const c = this.core;
    if (c === undefined) {
      return undefined;
    }
    try {
      return NativeEngine.funnel(c.nodeFunnel(this.clock(), maxAgeMs, thresholdMs));
    } catch (e) {
      return undefined;
    }
  }

  async sceneFunnel(sceneId: string, maxAgeMs: number, thresholdMs: number): Promise<NodeFunnel | undefined> {
    const c = this.core;
    if (c === undefined) {
      return undefined;
    }
    try {
      return NativeEngine.funnel(c.sceneFunnel(sceneId, this.clock(), maxAgeMs, thresholdMs));
    } catch (e) {
      return undefined;
    }
  }

  /** auto 换点需要重载时失败回滚来源与节点（§16.b③）；不需要时已连接就热切，热切失败同样回滚并抛出（HeyDeer #362）。 */
  async setSceneSource(sceneId: string, source: SceneSource): Promise<NodeSummary | undefined> {
    const now = this.clock();
    const old = this.findScene(sceneId);
    const a = this.call(CoreCall.OTHER, (c: MobileCore) => c.setSceneSource(sceneId, NativeEngine.coreSceneSource(source), now));
    if (a !== null) {
      // 先写回节点再写回来源：反过来 applySceneChange 会把刚恢复的来源改成 manual（HeyDeer #367）。
      const undo = () => {
        this.restoreScene(sceneId, a.previous, old);
      };
      if (a.needsReload) {
        this.queueSelect(a);
        await this.rollbackOnFailure(undo, () => this.reloadIfRunning());
      } else {
        const l = this.live();
        if (l !== undefined) {
          // 热切失败要传出去并回滚（HeyDeer #362）：不能让核心记着隧道没采纳的节点。
          await this.rollbackOnFailure(undo, () => this.selectOn(l, a));
        } else {
          this.queueSelect(a);
        }
      }
    }
    this.refreshScenes();
    const s = this.sceneState.value.find((x: Scene) => x.id === sceneId);
    return s !== undefined && s.selected.id >= BigInt(0) ? s.selected : undefined;
  }

  async setSceneException(sceneId: string, appId: string, nodeId?: NodeId): Promise<void> {
    const sc = this.findScene(sceneId);
    const ex = sc === undefined ? undefined : sc.exceptions.find((e) => e.appId === appId);
    const oldNode: bigint | undefined = ex !== undefined && ex.node !== undefined && ex.node !== null ? ex.node.id : undefined;
    this.call(CoreCall.OTHER, (c: MobileCore) => c.setSceneException(sceneId, appId, nodeId));
    await this.rollbackOnFailure(() => {
      this.requireCore().setSceneException(sceneId, appId, oldNode);
    }, () => this.reloadIfRunning());
    this.refreshScenes();
  }

  async previewSceneNodeFilter(sceneId: string, filter: string): Promise<NodeFilterPreview> {
    const f = NativeEngine.coreFilter(filter);
    const now = this.clock();
    const p = this.call(CoreCall.SET_SCENE_NODE_FILTER, (c: MobileCore) => c.previewSceneNodeFilter(sceneId, f, now));
    const sug = p.suggested;
    const ch = p.change;
    const out: NodeFilterPreview = {
      matching: p.matching,
      total: p.total,
      poolMatching: p.poolMatching,
      currentKept: p.currentKept,
      suggested: sug !== undefined && sug !== null ? NativeEngine.row(sug) : undefined,
      change: ch !== undefined && ch !== null ? NativeEngine.exitChange(ch) : undefined
    };
    return out;
  }

  async setSceneNodeFilter(sceneId: string, filter: string | undefined): Promise<void> {
    const f: CoreSceneNodeFilter | undefined = filter === undefined ? undefined : NativeEngine.coreFilter(filter);
    const sc = this.findScene(sceneId);
    const old: CoreSceneNodeFilter | undefined = sc !== undefined && sc.nodeFilter !== undefined && sc.nodeFilter !== null
      ? sc.nodeFilter : undefined;
    this.call(CoreCall.SET_SCENE_NODE_FILTER, (c: MobileCore) => c.setSceneNodeFilter(sceneId, f));
    // 场景组的热备成员随过滤变化（当前节点不变，§15.h）。
    await this.rollbackOnFailure(() => {
      this.requireCore().setSceneNodeFilter(sceneId, old);
    }, () => this.reloadIfRunning());
    this.refreshScenes();
  }

  // ── 4. 策略组（v1 UI 不展示；运行中内核经 MihomoClient）──────────────────
  policyGroups(): StateStream<PolicyGroup[]> {
    return this.groups;
  }

  /** 未连接 → 空页（Release 不造数）；组不存在 → group_not_found。成员 id 是 LiveNames 的负 id。 */
  async groupMembers(group: string, offset: number, limit: number): Promise<NodePage> {
    const l = this.live();
    if (l === undefined) {
      const empty: NodePage = { rows: [], offset: offset, total: 0 };
      return empty;
    }
    let total = -1;
    let members: GroupMember[] = [];
    try {
      const g = (await l.policyGroups()).find((x: CorePolicyGroup) => x.name === group);
      total = g === undefined ? -1 : g.memberCount;
      if (total >= 0) {
        members = await l.groupMembers(group, Math.max(0, offset), Math.min(500, Math.max(0, limit)));
      }
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.GROUP_MEMBERS);
    }
    if (total < 0) {
      throw new ZephyrError(ErrorCode.GROUP_NOT_FOUND, group);
    }
    const page: NodePage = {
      rows: members.map((m: GroupMember) => this.summary(m.name, m.proxyType, m.latencyMs)), offset: offset, total: total
    };
    return page;
  }

  async selectInGroup(group: string, nodeId: NodeId): Promise<void> {
    const l = this.live();
    if (l === undefined) {
      throw new ZephyrError(ErrorCode.NOT_RUNNING, 'tunnel not running');
    }
    const name = this.names.get(nodeId);
    if (name === undefined) {
      throw new ZephyrError(ErrorCode.NODE_NOT_FOUND, nodeId.toString());
    }
    try {
      await l.selectInGroup(group, name);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP);
    }
  }

  /** 只测该组；结果按成员负 id 推 latencyUpdates。 */
  async testGroup(group: string): Promise<void> {
    const l = this.live();
    if (l === undefined) {
      throw new ZephyrError(ErrorCode.NOT_RUNNING, 'tunnel not running');
    }
    let res: GroupMember[] = [];
    try {
      res = await l.testGroup(group, NativeEngine.TEST_URL, 5000);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.TEST_GROUP);
    }
    const now = this.clock();
    const ups: LatencyUpdate[] = [];
    for (const m of res) {
      const ms = NativeEngine.latency(m.latencyMs);
      if (ms !== undefined) {
        const id = LiveNames.idOf(m.name);
        this.names.set(id, m.name);
        const u: LatencyUpdate = { id: id, latencyMs: ms, at: now };
        ups.push(u);
      }
    }
    if (ups.length > 0) {
      this.latencyEvents.emit(ups);
    }
  }

  // ── 5. 节点库 ────────────────────────────────────────────────────────────
  async nodeIndex(): Promise<NodeIndex> {
    const now = this.clock();
    const ttl = this.ttlMs();
    const idx = this.call(CoreCall.NODE_INDEX, (c: MobileCore) => c.nodeIndex());
    let tested = 0;
    try {
      tested = this.requireCore().testedCount(now, ttl);
    } catch (e) {
      tested = 0;
    }
    const out: NodeIndex = { total: idx.total, sections: idx.sections.map((s) => NativeEngine.section(s)), testedCount: tested };
    return out;
  }

  async queryNodes(query: string): Promise<NodeQueryResult> {
    const r = this.call(CoreCall.OTHER, (c: MobileCore) => c.queryNodes(query));
    this.queries.set(r.token, query);
    const out: NodeQueryResult = {
      query: r.query,
      total: r.total,
      sections: r.sections.map((s) => NativeEngine.section(s)),
      highlights: r.highlights.slice(),
      tookMicros: r.tookMicros,
      token: r.token
    };
    return out;
  }

  /** §5：StaleToken（订阅更新重建了库）用原查询重查一次并继续滚动；行带缓存延迟（有效期内，-1 = 超时）。 */
  async nodeRows(token: number, offset: number, limit: number): Promise<NodePage> {
    const c = this.requireCore();
    const t = this.remapped.get(token) ?? token;
    let rows: NodeRow[] = [];
    let pageOffset = offset;
    let total = 0;
    try {
      const p = c.nodeRows(t, offset, limit);
      rows = p.rows;
      pageOffset = p.offset;
      total = p.total;
    } catch (e) {
      const err = CoreErrors.from(e as Object, CoreCall.OTHER);
      const q = this.queries.get(token);
      if (err.code !== ErrorCode.STALE_TOKEN || q === undefined) {
        throw err;
      }
      const fresh = this.call(CoreCall.OTHER, (x: MobileCore) => x.queryNodes(q)).token;
      this.queries.set(fresh, q);
      this.remapped.set(token, fresh);
      const p2 = this.call(CoreCall.OTHER, (x: MobileCore) => x.nodeRows(fresh, offset, limit));
      rows = p2.rows;
      pageOffset = p2.offset;
      total = p2.total;
    }
    let lat: Array<number | null> = [];
    try {
      lat = c.cachedLatencies(rows.map((r: NodeRow) => r.id), this.clock(), this.ttlMs());
    } catch (e) {
      lat = [];
    }
    const out: NodePage = {
      rows: rows.map((r: NodeRow, i: number) => NativeEngine.row(r, i < lat.length ? lat[i] : null)),
      offset: pageOffset,
      total: total
    };
    return out;
  }

  async node(id: NodeId): Promise<NodeDetail> {
    const d = this.call(CoreCall.NODE_DETAIL, (c: MobileCore) => c.nodeDetail(id));
    const out: NodeDetail = {
      summary: NativeEngine.row(d.row, d.latencyMs),
      server: d.server,
      port: d.port,
      subscription: d.subscription,
      extra: d.extra,
      latencyMs: NativeEngine.latency(d.latencyMs),
      latencyAt: d.latencyAt
    };
    return out;
  }

  /**
   * §14.u / §14.w：未连接 → tcpPingTargets + 本进程 TCP 握手（UDP 协议无目标，保持未测）→ recordLatencies；
   * 已连接 → latencyTestBatch → 本进程 zm_url_test（临时出站，不依赖 zm_start；App 不走隧道）→ recordUrlTest；
   * 本进程加载不了内核时退回握手。每批 ≤ 512，结果推 latencyUpdates。运行中成员（负 id）不在库里，跳过。
   */
  async testLatency(ids: NodeId[]): Promise<void> {
    const c = this.requireCore();
    const lib = ids.filter((id: NodeId) => id >= BigInt(0));
    for (let i = 0; i < lib.length; i += 512) {
      const chunk = lib.slice(i, i + 512);
      const tester = this.connected() ? await this.urlTesterLoader() : undefined;
      if (tester !== undefined) {
        await this.urlTestChunk(c, tester, chunk);
      } else {
        await this.tcpChunk(c, chunk);
      }
    }
  }

  private async tcpChunk(c: MobileCore, chunk: bigint[]): Promise<void> {
    let targets: TcpTarget[] = [];
    try {
      targets = c.tcpPingTargets(chunk);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
    if (targets.length === 0) {
      return;
    }
    const pts: PingTarget[] = targets.map((t: TcpTarget) => {
      const p: PingTarget = { id: t.id, host: t.host, port: t.port };
      return p;
    });
    const res = await TcpPinger.pingAll(pts);
    const now = this.clock();
    const samples: LatencySample[] = res.map((r: PingResult) => {
      const x: LatencySample = { id: r.id, ms: r.ms, at: now };
      return x;
    });
    try {
      c.recordLatencies(samples);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
    this.latencyEvents.emit(res.map((r: PingResult) => {
      const u: LatencyUpdate = { id: r.id, latencyMs: r.ms < 0 ? LATENCY_TIMEOUT : r.ms, at: now };
      return u;
    }));
  }

  private async urlTestChunk(c: MobileCore, m: MihomoNative, chunk: bigint[]): Promise<void> {
    let batch = '';
    try {
      batch = c.latencyTestBatch(chunk);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
    let out = '';
    try {
      out = await m.urlTest(batch, NativeEngine.TEST_URL, 5000, NativeEngine.URL_TEST_CONCURRENCY);
    } catch (e) {
      // 内核测速本身坏了：这批退回握手，不让测速整个失败。
      await this.tcpChunk(c, chunk);
      return;
    }
    if (out.indexOf('"error"') >= 0) {
      return;
    }
    let rec: LatencySample[] = [];
    try {
      rec = c.recordUrlTest(out, this.clock());
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
    if (rec.length > 0) {
      const now = this.clock();
      this.latencyEvents.emit(rec.map((r: LatencySample) => {
        const u: LatencyUpdate = { id: r.id, latencyMs: r.ms < 0 ? LATENCY_TIMEOUT : r.ms, at: now };
        return u;
      }));
    }
  }

  /** §17.c E20：暂按 Android 32（契约上限）。 */
  static readonly URL_TEST_CONCURRENCY: number = 32;

  latencyUpdates(): EventStream<LatencyUpdate[]> {
    return this.latencyEvents;
  }

  // ── 6. 规则 ──────────────────────────────────────────────────────────────
  async ruleStats(): Promise<RuleStats> {
    const s = this.call(CoreCall.RULE_STATS, (c: MobileCore) => c.ruleStats());
    const layers: RuleLayer[] = s.layers.map((l) => {
      const v: RuleLayer = { index: l.index, kind: NativeEngine.layerKind(l.kind), name: l.name, count: l.count, note: l.note };
      return v;
    });
    const out: RuleStats = { total: s.total, layers: layers, compiled: true, diskBytes: s.diskBytes };
    return out;
  }

  async testRule(input: string): Promise<RuleTrace> {
    const t = this.call(CoreCall.TEST_RULE, (c: MobileCore) => c.testRule(input));
    // 场景 / 出口补充是平台的事：按策略名对场景名或 id（同 Android）。
    const p = t.policy.toLowerCase();
    const scene = this.sceneState.value.find((s: Scene) => s.name.toLowerCase() === p || s.id.toLowerCase() === p);
    const out: RuleTrace = {
      input: t.input,
      isIp: t.isIp,
      layerIndex: t.layerIndex,
      rule: t.rule,
      ruleNo: t.ruleNo,
      policy: t.policy,
      scene: scene,
      tookMicros: t.tookMicros
    };
    return out;
  }

  // ── 7. 订阅 ──────────────────────────────────────────────────────────────
  subscriptions(): StateStream<Subscription[]> {
    this.refreshSubs();
    return this.subs;
  }

  async subscriptionsSummary(): Promise<SubscriptionsSummary> {
    const r = this.call(CoreCall.OTHER, (c: MobileCore) => c.subscriptionsSummary());
    const s: SubscriptionsSummary = { count: r.count, totalNodes: r.totalNodes };
    return s;
  }

  /**
   * url / qr / clipboard 走 §15（同步码、clash:// 安装链接、裸链接，可能多条）；剪贴板里整段 Clash 配置与文件导入是本地配置。
   * 返回第一条导入结果。
   */
  async importSubscription(source: ImportSource, payload: string): Promise<Subscription> {
    this.requireCore();
    const p = payload.trim();
    if (p.length === 0) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_INVALID, 'empty');
    }
    const local = source === ImportSource.FILE || (source === ImportSource.CLIPBOARD && ImportPayloads.looksLikeConfig(p));
    if (local) {
      const s = await this.importOne(undefined, p, undefined, undefined);
      this.afterLibraryChange();
      return s;
    }
    const items = this.parseImportPayload(p).items;
    let first: Subscription | undefined = undefined;
    try {
      for (const it of items) {
        const s = await this.importOne(it.url, p, it.name, it.autoUpdateHours);
        if (first === undefined) {
          first = s;
        }
      }
    } finally {
      if (first !== undefined) {
        this.afterLibraryChange();
      }
    }
    if (first === undefined) {
      throw new ZephyrError(ErrorCode.CANCELLED, 'nothing imported');
    }
    return first;
  }

  /** §15：核心解析（单一事实来源）；.so 未加载时用 ArkTS 版（同 Android 的 Kotlin 兜底）。 */
  parseImportPayload(payload: string): ImportPayload {
    const b = this.bindings;
    if (b === undefined) {
      try {
        return ImportPayloads.parse(payload);
      } catch (e) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_INVALID,
          e instanceof ImportPayloadError ? (e as ImportPayloadError).message : 'invalid');
      }
    }
    try {
      const r = b.parseImportPayload(payload);
      const items: ImportItem[] = r.items.map((i) => {
        const v: ImportItem = { name: i.name, url: i.url, autoUpdateHours: i.autoUpdateHours };
        return v;
      });
      const kind = r.kind === 'zephyr' ? ImportPayloadKind.ZEPHYR
        : r.kind === 'clashInstall' ? ImportPayloadKind.CLASH_INSTALL : ImportPayloadKind.URL;
      const out: ImportPayload = { kind: kind, items: items };
      return out;
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.PARSE_IMPORT_PAYLOAD);
    }
  }

  async importItem(source: ImportSource, item: ImportItem): Promise<Subscription> {
    this.requireCore();
    const s = await this.importOne(item.url.trim(), item.url, item.name, item.autoUpdateHours);
    this.afterLibraryChange();
    return s;
  }

  /** 拉取（有 url 时）并导入一条。名字：载荷 > 响应文件名 > 主机。 */
  private async importOne(url: string | undefined, body: string, name: string | undefined,
    autoHours: number | undefined): Promise<Subscription> {
    let got: FetchedBody;
    if (url !== undefined) {
      const lower = url.toLowerCase();
      if (!lower.startsWith('https://') && !lower.startsWith('http://')) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_INVALID, 'not a subscription link');
      }
      got = await this.fetch(url);
    } else {
      const local: FetchedBody = { body: body };
      got = local;
    }
    const n = name ?? (got.fileName !== undefined && got.fileName.length > 0 ? got.fileName : NativeEngine.defaultName(url));
    const hours = autoHours ?? this.settingsState.value.autoUpdateHours;
    const fetched: FetchedSubscription = { body: got.body, userinfo: got.userinfo, nowMillis: this.clock() };
    const s = await this.callAsync(CoreCall.IMPORT_SUBSCRIPTION,
      (c: MobileCore) => c.importSubscription(n, url, fetched, hours, undefined));
    this.samples.write(s.id, got.body); // §26.b 试运行样本
    return NativeEngine.sub(s);
  }

  private async fetch(url: string): Promise<FetchedBody> {
    const b = this.bindings;
    if (b === undefined) {
      throw new ZephyrError(ErrorCode.CORE_CRASHED, 'libcore_ohos.so not packaged');
    }
    const proxy = await this.fetchProxy();
    const opts: FetchOptions = { userAgent: await this.userAgent(), proxy: proxy };
    const t = this.fetchTransport;
    if (t !== undefined) {
      opts.transport = t;
    }
    return SubscriptionFetch.fetch(b, url, opts);
  }

  /** EntryAbility 注入（§17.d UA）：App 版本（BundleInfo.versionName）与 HarmonyOS 版本。 */
  setClientInfo(appVersion: string | undefined, osVersion: string | undefined): void {
    this.appVersion = appVersion;
    this.osVersion = osVersion;
  }

  /** 测试注入：订阅拉取的单跳请求。 */
  setFetchTransport(t: FetchTransport | undefined): void {
    this.fetchTransport = t;
  }

  /** §16.i② / §17.d：内置 mihomo 版本取本进程测速内核的 zm_version（只试一次，拿不到写 unknown）。 */
  private async userAgent(): Promise<string> {
    if (!this.mihomoVersionTried) {
      this.mihomoVersionTried = true;
      try {
        const m = await this.urlTesterLoader();
        this.mihomoVersion = m === undefined ? undefined : m.version();
      } catch (e) {
        this.mihomoVersion = undefined;
      }
    }
    return SubscriptionFetch.userAgent(this.appVersion, this.osVersion, this.mihomoVersion);
  }

  /**
   * §16.i④ / §17.d：App 在 blockedApplications 里不进隧道；隧道运行（或正在起）时经回环 mixed 端口拉取，鉴权跟随该端口
   * 当时的配置。鸿蒙目前只有用户开了本地代理时才有这个端口：没开 → 不直连（会暴露真实出口、也到不了只能经隧道访问的订阅），
   * 报 subscription_fetch_failed「断开后更新」；要密码却读不到凭据同样不直连。
   */
  private async fetchProxy(): Promise<FetchProxy | undefined> {
    const h = this.hooks;
    if (!this.connected() && (h === undefined || !(h.starting() || h.tunnelUp()))) {
      return undefined;
    }
    const s = this.settingsState.value;
    if (!s.localProxyEnabled) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, NativeEngine.DISCONNECT_TO_UPDATE);
    }
    if (!s.localProxyAuth) {
      const open: FetchProxy = { port: s.localProxyPort };
      return open;
    }
    let cred: string | undefined = undefined;
    try {
      cred = await this.creds().peek();
    } catch (e) {
      cred = undefined;
    }
    const i = cred === undefined ? -1 : cred.indexOf(':');
    if (cred === undefined || i <= 0) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, NativeEngine.DISCONNECT_TO_UPDATE);
    }
    const p: FetchProxy = { port: s.localProxyPort, username: cred.substring(0, i), password: cred.substring(i + 1) };
    return p;
  }

  /** 已连接但没有可用的回环 mixed 端口时拉取订阅的错误信息（UI 据此提示“断开后更新”）。 */
  static readonly DISCONNECT_TO_UPDATE: string = 'disconnect to update: no loopback mixed port while connected';

  private fetchUrl(id: string): string {
    const url = this.call(CoreCall.OTHER, (c: MobileCore) => c.subscriptionFetchUrl(id));
    if (url === null) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_INVALID, 'local profile');
    }
    return url;
  }

  async previewUpdate(id: string): Promise<SubscriptionDiff> {
    const got = await this.fetch(this.fetchUrl(id));
    const fetched: FetchedSubscription = { body: got.body, userinfo: got.userinfo, nowMillis: this.clock() };
    return NativeEngine.diff(await this.callAsync(CoreCall.PREVIEW_SUBSCRIPTION_UPDATE,
      (c: MobileCore) => c.previewSubscriptionUpdate(id, fetched)));
  }

  /**
   * 拉取 + 核心更新，然后按 §29.c 至多重载一次（reloadAfterUpdates）。重载失败 core_crashed，更新本身已落盘不回滚（同 Android）。
   */
  async updateSubscription(id: string): Promise<SubscriptionDiff> {
    const d = await this.fetchAndUpdate(id);
    await this.reloadAfterUpdates([d]);
    return d;
  }

  private async fetchAndUpdate(id: string): Promise<SubscriptionDiff> {
    return (await this.fetchAndInstall(id)).diff;
  }

  /** 拉取 + 核心更新（核心拒收则什么都不记）；返回 diff 与刚装进核心的正文（= 之后的 §26.b 试运行样本）。 */
  private async fetchAndInstall(id: string): Promise<InstalledBody> {
    const got = await this.fetch(this.fetchUrl(id));
    const fetched: FetchedSubscription = { body: got.body, userinfo: got.userinfo, nowMillis: this.clock() };
    const d = await this.callAsync(CoreCall.UPDATE_SUBSCRIPTION,
      (c: MobileCore) => c.updateSubscription(id, fetched, undefined));
    this.samples.write(id, got.body); // §26.b 试运行样本：核心收下之后才记
    this.afterLibraryChange();
    const out: InstalledBody = { diff: NativeEngine.diff(d), body: got.body };
    return out;
  }

  /**
   * 契约 §29.c（移植桌面 f157078f；同 Android updateDue → reloadIfRunning(onlyIfChanged = true)）：一批订阅更新之后，
   * 隧道没在跑 → 什么都不做（reloadIfRunning 本身如此；连接中排队）；在跑 → 本批有 isActive && contentChanged 的 diff 时
   * 直接重写配置并重载，否则让扩展重新生成配置、与在用的文本不同才重载（兜底场景注入、规则集等间接变化）。一批至多一次。
   */
  private async reloadAfterUpdates(diffs: SubscriptionDiff[]): Promise<void> {
    if (diffs.length === 0) {
      return;
    }
    await this.reloadIfRunning(!NativeEngine.activeContentChanged(diffs));
  }

  /** 纯函数：§29.c 第一条（本批里某个生效订阅的正文真的变了）。 */
  static activeContentChanged(diffs: SubscriptionDiff[]): boolean {
    return diffs.some((d: SubscriptionDiff) => d.isActive === true && d.contentChanged === true);
  }

  /** 全部更新：单个失败不影响其余；有成功的按 §29.c 合并为至多一次重载。 */
  async updateAll(): Promise<SubscriptionDiff[]> {
    const ids = this.refreshSubs().filter((s: Subscription) => s.url !== undefined).map((s: Subscription) => s.id);
    const out: SubscriptionDiff[] = [];
    if (ids.length > 0) {
      // 隧道在跑却没有回环 mixed 端口：整批不直连，把“断开后更新”交给 UI 提示（HeyDeer #367），不再吞成 0 个。
      await this.fetchProxy();
    }
    for (const id of ids) {
      try {
        out.push(await this.fetchAndUpdate(id));
      } catch (e) {
        // 单个失败不影响其余（同 Android updateAll）。
      }
    }
    await this.reloadAfterUpdates(out);
    return out;
  }

  /**
   * 后台自动更新（§16.c autoUpdateHours，§29.c）：更新所有到期的订阅（核心 dueSubscriptions，0 = 手动的不在内），
   * 然后按 §29.c 至多重载一次；重载失败只记日志（新内容已保存，同 Android updateDue）。返回更新成功的 id；失败的留给下次
   * （核心仍算到期）。隧道运行中却没有回环 mixed 端口时整批跳过（§17.d 不直连），断开后再更新。
   */
  async updateDue(): Promise<string[]> {
    const c = this.core;
    if (c === undefined) {
      return [];
    }
    let due: string[] = [];
    try {
      due = c.dueSubscriptions(this.clock());
    } catch (e) {
      return [];
    }
    if (due.length === 0) {
      return [];
    }
    try {
      await this.fetchProxy();
    } catch (e) {
      this.appLog(LogLevel.INFO, 'auto-update deferred: ' + ZephyrError.from(e as Object).message);
      return [];
    }
    const ids: string[] = [];
    const diffs: SubscriptionDiff[] = [];
    for (const id of due) {
      try {
        diffs.push(await this.fetchAndUpdate(id));
        ids.push(id);
      } catch (e) {
        this.appLog(LogLevel.WARNING, 'auto-update failed: ' + ZephyrError.from(e as Object).message);
      }
    }
    try {
      await this.reloadAfterUpdates(diffs);
    } catch (e) {
      this.appLog(LogLevel.WARNING, 'auto-update reload failed: ' + ZephyrError.from(e as Object).message);
    }
    return ids;
  }

  /**
   * 删的是生效订阅（列表第一个，§22.a）且隧道运行中 / 正在起：核心已把第二个提为生效并同步规则层，用它重写配置并重载
   * （失败 core_crashed，删除保留，同 setActiveSubscription）；删光了 → 断开并停掉扩展（没有可用配置，HeyDeer #367）。
   */
  async deleteSubscription(id: string): Promise<void> {
    const before = this.subs.value.length > 0 ? this.subs.value[0].id : undefined;
    await this.callAsync(CoreCall.OTHER, (c: MobileCore) => c.deleteSubscription(id));
    this.samples.delete(id);
    this.afterLibraryChange();
    if (before !== id) {
      return;
    }
    const h = this.hooks;
    if (this.subs.value.length === 0) {
      if (h !== undefined && (this.connected() || h.starting())) {
        await this.disconnect();
        await h.stop();
      }
      return;
    }
    await this.reloadIfRunning();
  }

  /**
   * §22.a：核心移到第一位并同步第 2 层规则（节点库不重建）。顺序变了且隧道运行中 → 用新的第一个订阅重写配置并重载
   * （§16.b③：连接中排队；失败 core_crashed，新顺序保留，同 Android）。
   */
  async setActiveSubscription(id: string): Promise<Subscription[]> {
    const before = this.subs.value.length > 0 ? this.subs.value[0].id : undefined;
    const list = await this.callAsync(CoreCall.OTHER, (c: MobileCore) => c.setActiveSubscription(id));
    const out = list.map((s: CoreSubscription) => NativeEngine.sub(s));
    this.subs.value = out;
    this.refreshScenes();
    if (before !== id) {
      await this.reloadIfRunning();
    }
    return out;
  }

  async runtimeConfigNotes(subscriptionId: string): Promise<string[]> {
    return this.call(CoreCall.OTHER, (c: MobileCore) => c.runtimeConfigNotes(subscriptionId));
  }

  // ── §24 解锁检测 ─────────────────────────────────────────────────────────
  private unlockCatalogCache: UnlockSpec[] | undefined = undefined;

  /** core 带 unlock feature 且本进程能加载带探测监听的 libzmihomo（App 自身不走隧道，监听开在本进程）。 */
  async unlockAvailable(): Promise<boolean> {
    if (this.core === undefined || this.unlockSpecs().length === 0) {
      return false;
    }
    try {
      const m = await this.urlTesterLoader();
      return m !== undefined && m.probeSupported();
    } catch (e) {
      return false;
    }
  }

  private unlockSpecs(): UnlockSpec[] {
    if (this.unlockCatalogCache === undefined) {
      let list: CoreUnlockSpec[] | undefined = undefined;
      try {
        list = this.bindings === undefined ? undefined : this.bindings.unlockCatalog();
      } catch (e) {
        list = undefined;
      }
      if (list === undefined) {
        return [];
      }
      this.unlockCatalogCache = list.map((x: CoreUnlockSpec): UnlockSpec => {
        const o: UnlockSpec = { id: x.id, name: x.name, category: NativeEngine.unlockCategory(x.category), surface: x.surface };
        return o;
      });
    }
    return this.unlockCatalogCache;
  }

  async unlockCatalog(): Promise<UnlockSpec[]> {
    return this.unlockSpecs().slice();
  }

  async unlockResults(id: NodeId): Promise<UnlockResult[]> {
    const c = this.core;
    if (c === undefined || id < BigInt(0) || this.unlockSpecs().length === 0) {
      return [];
    }
    return this.savedUnlock(c, id);
  }

  private savedUnlock(c: MobileCore, id: NodeId): UnlockResult[] {
    try {
      return c.unlockResults(id, Unlocks.MAX_AGE_MS).map((r: CoreUnlockResult) => NativeEngine.unlockResult(r));
    } catch (e) {
      return [];
    }
  }

  /**
   * §24.c 平台流程：unlockProbeDefinition → 本进程 zm_probe_listener_open → UnlockRunner.run（tokio 阻塞线程池）→
   * recordUnlock（只跑部分 id 时先并入旧结果）→ finally 关监听。ticket.cancel() 取消 runner（抛 cancelled，不保存）。
   */
  async runUnlock(id: NodeId, ids: string[], ticket: UnlockTicket): Promise<UnlockResult[]> {
    const c = this.requireCore();
    if (id < BigInt(0)) {
      throw new ZephyrError(ErrorCode.NODE_NOT_FOUND, 'not a library node');
    }
    const b = this.bindings;
    const m = await this.urlTesterLoader();
    if (b === undefined || m === undefined || !m.probeSupported()) {
      throw new ZephyrError(ErrorCode.INTERNAL, 'probe listener unavailable');
    }
    const def = this.call(CoreCall.NODE_DETAIL, (core: MobileCore) => core.unlockProbeDefinition(id));
    if (ticket.cancelled) {
      throw new ZephyrError(ErrorCode.CANCELLED, 'unlock cancelled');
    }
    let answer = '';
    try {
      answer = m.probeOpen(def, Unlocks.IDLE_MS);
    } catch (e) {
      throw new ZephyrError(ErrorCode.INTERNAL, 'probe listener: ' + ZephyrError.from(e as Object).message);
    }
    const why: string[] = [];
    const l: ProbeListener | undefined = Unlocks.listener(answer, why);
    if (l === undefined) {
      throw new ZephyrError(ErrorCode.INTERNAL, 'probe listener: ' + (why.length > 0 ? why[0] : 'failed'));
    }
    try {
      const runner = b.unlockRunner();
      if (runner === undefined) {
        throw new ZephyrError(ErrorCode.INTERNAL, 'unlock runner unavailable');
      }
      ticket.onCancel(() => runner.cancel());
      let fresh: CoreUnlockResult[] = [];
      try {
        fresh = await runner.run(Unlocks.proxyUrl(l), ids, 0);
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.OTHER);
      }
      const mapped = fresh.map((r: CoreUnlockResult) => NativeEngine.unlockResult(r));
      const all = ids.length === 0 ? mapped : Unlocks.merge(this.savedUnlock(c, id), mapped, this.unlockSpecs());
      const now = this.clock();
      this.call(CoreCall.OTHER, (core: MobileCore) => core.recordUnlock(id,
        all.map((r: UnlockResult) => NativeEngine.coreUnlockResult(r)), now));
      return all;
    } finally {
      m.probeClose(l.id);
    }
  }

  static unlockCategory(c: CoreUnlockCategory): UnlockCategory {
    return c === 'streaming' ? UnlockCategory.STREAMING : UnlockCategory.AI;
  }

  static unlockVerdict(v: CoreUnlockVerdict): UnlockVerdict {
    switch (v) {
      case 'available':
        return UnlockVerdict.AVAILABLE;
      case 'restricted':
        return UnlockVerdict.RESTRICTED;
      case 'partial':
        return UnlockVerdict.PARTIAL;
      default:
        return UnlockVerdict.UNDETERMINED;
    }
  }

  static unlockBasis(v: CoreUnlockBasis): UnlockBasis {
    switch (v) {
      case 'service_response':
        return UnlockBasis.SERVICE_RESPONSE;
      case 'official_list':
        return UnlockBasis.OFFICIAL_LIST;
      case 'inferred':
        return UnlockBasis.INFERRED;
      default:
        return UnlockBasis.NONE;
    }
  }

  static coreUnlockVerdict(v: UnlockVerdict): CoreUnlockVerdict {
    switch (v) {
      case UnlockVerdict.AVAILABLE:
        return 'available';
      case UnlockVerdict.RESTRICTED:
        return 'restricted';
      case UnlockVerdict.PARTIAL:
        return 'partial';
      default:
        return 'undetermined';
    }
  }

  static coreUnlockBasis(v: UnlockBasis): CoreUnlockBasis {
    switch (v) {
      case UnlockBasis.SERVICE_RESPONSE:
        return 'service_response';
      case UnlockBasis.OFFICIAL_LIST:
        return 'official_list';
      case UnlockBasis.INFERRED:
        return 'inferred';
      default:
        return 'none';
    }
  }

  static coreUnlockSurface(v: string): CoreUnlockSurface {
    switch (v) {
      case 'app':
        return 'app';
      case 'api':
        return 'api';
      case 'cli':
        return 'cli';
      case 'ide':
        return 'ide';
      case 'stream':
        return 'stream';
      default:
        return 'web';
    }
  }

  static unlockResult(r: CoreUnlockResult): UnlockResult {
    const o: UnlockResult = {
      id: r.id,
      name: r.name,
      category: NativeEngine.unlockCategory(r.category),
      surface: r.surface,
      verdict: NativeEngine.unlockVerdict(r.verdict),
      basis: NativeEngine.unlockBasis(r.basis),
      region: r.region,
      reason: r.reason,
      noteKey: r.noteKey,
      evidence: r.evidence.map((e: CoreUnlockEvidence): UnlockEvidence => {
        const x: UnlockEvidence = { request: e.request, observed: e.observed };
        return x;
      }),
      elapsedMs: r.elapsedMs,
      verifiedAt: r.verifiedAt,
      ruleStale: r.ruleStale
    };
    return o;
  }

  static coreUnlockResult(r: UnlockResult): CoreUnlockResult {
    const o: CoreUnlockResult = {
      id: r.id,
      name: r.name,
      category: r.category === UnlockCategory.STREAMING ? 'streaming' : 'ai',
      surface: NativeEngine.coreUnlockSurface(r.surface),
      verdict: NativeEngine.coreUnlockVerdict(r.verdict),
      basis: NativeEngine.coreUnlockBasis(r.basis),
      region: r.region,
      reason: r.reason,
      noteKey: r.noteKey,
      evidence: r.evidence.map((e: UnlockEvidence): CoreUnlockEvidence => {
        const x: CoreUnlockEvidence = { request: e.request, observed: e.observed };
        return x;
      }),
      elapsedMs: Math.max(0, r.elapsedMs),
      verifiedAt: r.verifiedAt,
      ruleStale: r.ruleStale
    };
    return o;
  }

  // ── §26 订阅覆写脚本 ─────────────────────────────────────────────────────
  /** §26.b：.so 带 `script` feature 且已打开核心时 true（旧 .so 没有这个导出 → false，入口隐藏）。 */
  overrideScriptSupported(): boolean {
    const b = this.bindings;
    if (b === undefined || this.core === undefined) {
      return false;
    }
    try {
      return b.overrideScriptSupported();
    } catch (e) {
      return false;
    }
  }

  async overrideScript(subscriptionId: string): Promise<string | undefined> {
    const src = this.call(CoreCall.OTHER, (c: MobileCore) => c.overrideScript(subscriptionId));
    return src === null ? undefined : src;
  }

  async overrideScriptStatus(subscriptionId: string): Promise<OverrideScriptRun | undefined> {
    const r = this.call(CoreCall.OTHER, (c: MobileCore) => c.overrideScriptStatus(subscriptionId));
    return r === null ? undefined : NativeEngine.scriptRun(r);
  }

  /**
   * §26.b：核心对原始正文执行并落盘（失败什么都不改 → override_invalid）。随后同订阅更新走 §16.b③：未运行不做、
   * 连接中排队、已连接重建配置并在变化时重载；重载失败 undoOverrideScript（旧脚本 / 生效正文 / 状态原样恢复，不重跑）后抛原错误。
   */
  async setOverrideScript(subscriptionId: string, source: string | undefined): Promise<OverrideScriptRun | undefined> {
    const src = OverrideScripts.normalized(source);
    const run = await this.callAsync(CoreCall.SET_OVERRIDE_SCRIPT,
      (c: MobileCore) => c.setOverrideScript(subscriptionId, src));
    this.afterLibraryChange();
    try {
      await this.reloadIfRunning(true);
    } catch (e) {
      try {
        await this.callAsync(CoreCall.OTHER, (c: MobileCore) => c.undoOverrideScript(subscriptionId));
      } catch (u) {
        this.appLog(LogLevel.WARNING, 'undoOverrideScript failed: ' + ZephyrError.from(u as Object).message);
      }
      this.afterLibraryChange();
      throw e as Error;
    }
    if (run === null) {
      return undefined;
    }
    if (run.message !== undefined && run.message !== null) {
      this.appLog(LogLevel.INFO, 'override script: ' + this.redactDiagnostic(run.message));
    }
    return NativeEngine.scriptRun(run);
  }

  /**
   * §26.b / §26.g `testOverrideScript`：对订阅**已装进核心**的原始正文试运行 source，不落盘。样本 = 导入 / 更新时核心收下的
   * 正文（ScriptSamples，只在核心接受之后写）。没有缓存（缓存出现之前导入的订阅）时不另拉一份只给预览用的正文——那可能与
   * setOverrideScript 实际改写的正文不同——而是按 §17.d 拉取后走一次正常更新（updateSubscription，含 §29.c 重载），让试运行与
   * 保存用同一份正文；核心拒收则抛错、什么都不缓存。本地配置没有来源 → subscription_invalid(LOCAL_NO_SAMPLE)，
   * 编辑器据此直接保存（核心 setOverrideScript 对已装正文执行，失败什么都不改）。
   * 脚本失败体现在返回值（ok = false），不抛；只有拿不到样本 / 样本无效才抛。
   */
  async testOverrideScript(subscriptionId: string, source: string): Promise<OverrideScriptRun> {
    this.requireCore();
    let sample = this.samples.read(subscriptionId);
    if (sample === undefined) {
      const url = this.call(CoreCall.OTHER, (c: MobileCore) => c.subscriptionFetchUrl(subscriptionId));
      if (url === null) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_INVALID, OverrideScripts.LOCAL_NO_SAMPLE);
      }
      const installed = await this.fetchAndInstall(subscriptionId);
      await this.reloadAfterUpdates([installed.diff]);
      sample = installed.body;
    }
    const body = sample;
    const run = await this.callAsync(CoreCall.TEST_OVERRIDE_SCRIPT,
      (c: MobileCore) => c.testOverrideScript(source, body));
    if (run.message !== undefined && run.message !== null) {
      this.appLog(LogLevel.INFO, 'override script test: ' + this.redactDiagnostic(run.message));
    }
    return NativeEngine.scriptRun(run);
  }

  /** core-ohos OverrideScriptRun → 平台模型（未知类别按 undefined，UI 回落通用文案）。 */
  static scriptRun(r: CoreOverrideScriptRun): OverrideScriptRun {
    const out: OverrideScriptRun = {
      ok: r.ok,
      error: OverrideScripts.kind(r.error),
      message: r.message,
      logs: r.logs.map((l: CoreOverrideScriptLog): OverrideScriptLog => {
        const o: OverrideScriptLog = { level: l.level, message: l.message };
        return o;
      }),
      ignoredKeys: r.ignoredKeys.slice(),
      durationMs: r.durationMs,
      nodeCount: r.nodeCount
    };
    if (r.diff !== undefined && r.diff !== null) {
      out.diff = NativeEngine.diff(r.diff);
    }
    return out;
  }

  /** §22.b：核心 redactDiagnostic；.so 未加载或调用失败时用同形状的 ArkTS 版。 */
  redactDiagnostic(text: string): string {
    const b = this.bindings;
    if (b === undefined) {
      return Diagnostics.fallbackRedact(text);
    }
    try {
      return b.redactDiagnostic(text);
    } catch (e) {
      return Diagnostics.fallbackRedact(text);
    }
  }

  // ── 8. 连接、日志、设置 ──────────────────────────────────────────────────
  activeConnections(): EventStream<ConnectionInfo[]> {
    return this.connEvents;
  }

  async closeConnection(id: string): Promise<void> {
    const l = this.live();
    if (l === undefined) {
      return;
    }
    try {
      await l.closeConnection(id);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
  }

  async closeAll(): Promise<void> {
    const l = this.live();
    if (l === undefined) {
      return;
    }
    try {
      await l.closeAllConnections();
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
  }

  /** 已连接时每秒 MihomoClient.recentHosts(limit ≤ 50)；流是共享的，limit 取最近一次调用的值。 */
  recentHosts(limit: number): EventStream<ConnectionInfo[]> {
    this.hostLimit = limit;
    return this.hostEvents;
  }

  /** §13：运行中连接的轨迹；未连接 not_running，host 当前无连接 node_not_found。 */
  async connectionTrace(host: string): Promise<ConnectionTrace> {
    const l = this.live();
    if (l === undefined) {
      this.requireCore();
      throw new ZephyrError(ErrorCode.NOT_RUNNING, 'trace needs a running core');
    }
    let t: HostTrace;
    try {
      t = await l.hostTrace(host);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.CONNECTION_TRACE);
    }
    const direct = t.node === 'DIRECT';
    const via = t.chain.length > 2 ? t.chain.slice(1, t.chain.length - 1).join(' · ') : undefined;
    const out: ConnectionTrace = {
      host: t.host, lastSeenAt: t.lastSeenAt, connections: t.connections, totalBytes: t.totalBytes, rule: t.rule,
      scene: t.scene, node: direct ? undefined : this.summary(t.node, undefined, undefined), via: via
    };
    const ov = this.exactOverride(host);
    if (ov !== null) {
      const o: TraceOverride = { target: NativeEngine.traceTarget(ov.target), sceneId: ov.sceneId, persistent: ov.persistent };
      out.override = o;
    }
    return out;
  }

  /** 契约 §13：核心记下覆写，运行中重载；重载失败恢复原覆写（§16.b③）。 */
  async overrideHost(host: string, target: TraceTarget, sceneId: string | undefined, persistent: boolean): Promise<void> {
    let old: HostOverride | null = null;
    try {
      old = this.requireCore().hostOverride(host);
    } catch (e) {
      old = null;
    }
    this.call(CoreCall.OVERRIDE_HOST, (c: MobileCore) => c.overrideHost(host, NativeEngine.coreTarget(target), sceneId, persistent));
    const prev = old;
    const before = this.sessionOverrides.get(host);
    this.trackSession(host, NativeEngine.coreTarget(target), sceneId, persistent);
    try {
      await this.rollbackOnFailure(() => {
        const c = this.requireCore();
        if (prev !== null && NativeEngine.normHost(prev.host) === NativeEngine.normHost(host)) {
          c.overrideHost(prev.host, prev.target, prev.sceneId, prev.persistent);
        } else {
          // 没有这条主机自己的旧覆写（含只命中父域后缀）：删掉新建的子域条目，父域条目原样保留。
          c.overrideHost(host, 'unchanged', undefined, persistent);
        }
        if (before !== undefined) {
          this.sessionOverrides.set(host, before);
        } else {
          this.sessionOverrides.delete(host);
        }
      }, () => this.reloadIfRunning());
    } finally {
      // 重载（含回滚后）以文件里的全集为准：成功 = 新集合，失败 = 回滚后的旧集合。
      this.publishSessionOverrides();
    }
  }

  /** 会话级例外记账：persistent 的在核心磁盘上，不记；target = unchanged 等于撤掉。 */
  private trackSession(host: string, target: CoreTraceTarget, sceneId: string | undefined, persistent: boolean): void {
    if (persistent || target === 'unchanged') {
      this.sessionOverrides.delete(host);
    } else {
      const it: SessionOverrideItem = { host: host, target: target, sceneId: sceneId };
      this.sessionOverrides.set(host, it);
    }
    this.publishSessionOverrides();
  }

  logs(): EventStream<LogLine> {
    return this.logEvents;
  }

  /** §16.h：运行中热改 mihomo 日志级别；未连接时无事可做（下次启动按 info）。 */
  async setLogLevel(level: LogLevel): Promise<void> {
    const l = this.live();
    if (l === undefined) {
      return;
    }
    try {
      await l.setLogLevel(level);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
  }

  settings(): StateStream<Settings> {
    return this.settingsState;
  }

  /**
   * 设置落盘由 SettingsStore 负责（这里抛错它就不写盘）。同步核心的测速有效期（§15.e）与各订阅的自动更新间隔
   * （§16.c / §16.g②，0 = 手动的不动）。E15：DNS / 本地代理变了且隧道运行中 → 改写意图并热重载；失败把设置、
   * 有效期、各订阅间隔都恢复原值再抛错（§16.b③），页面提示“未能应用更改”。MTU / IPv6 / TUN 栈需重连，不重载。
   */
  async updateSettings(patch: Settings): Promise<void> {
    const old = this.settingsState.value;
    const s = copySettings(patch);
    this.settingsState.value = s;
    this.applyTtl(s);
    const changed = old.autoUpdateHours !== s.autoUpdateHours ? this.applyAutoUpdateToAll(s.autoUpdateHours) : [];
    if (!NativeEngine.affectsRuntime(old, s)) {
      return;
    }
    try {
      if (s.localProxyEnabled && s.localProxyAuth && this.connected()) {
        // 扩展只读凭据：刚打开“需要密码”时先在本进程生成，否则扩展读不到就不开本地代理。
        await this.localProxyCredential();
      }
      await this.reloadIfRunning();
    } catch (e) {
      this.settingsState.value = old;
      this.applyTtl(old);
      this.restoreAutoUpdate(changed);
      // reloadIfRunning 已把新值写进启动意图；失败后把意图也改回旧设置，否则扩展重启会读到被拒的 DNS / 本地代理。
      const hk = this.hooks;
      if (hk !== undefined && this.connected()) {
        try {
          hk.amend(old, this.connection.value.mode);
        } catch (u) {
          this.appLog(LogLevel.WARNING, 'intent rollback failed: ' + ZephyrError.from(u as Object).message);
        }
      }
      throw e as Error;
    }
  }

  /** 启动回放：只设当前值与核心的测速有效期；各订阅自己的间隔（导入时可能各不相同）不动，不重载（HeyDeer #367）。 */
  async restoreSettings(saved: Settings): Promise<void> {
    const s = copySettings(saved);
    this.settingsState.value = s;
    this.applyTtl(s);
  }

  /** E15 / §28.d：进运行配置、可热重载的字段（iOS affectsRuntime；TUN 栈 / MTU / IPv6 需重连，不在内）。 */
  static affectsRuntime(a: Settings, b: Settings): boolean {
    const da = a.dns;
    const db = b.dns;
    return da.fakeIp !== db.fakeIp || da.ipv6 !== db.ipv6 || da.nameservers.join('\n') !== db.nameservers.join('\n') ||
      da.fallback.join('\n') !== db.fallback.join('\n') || a.localProxyEnabled !== b.localProxyEnabled ||
      a.localProxyPort !== b.localProxyPort || a.localProxyAuth !== b.localProxyAuth ||
      a.webrtcLeakProtection !== b.webrtcLeakProtection;
  }

  /** 返回改过的 [订阅 id, 原小时数]，供回滚。 */
  private applyAutoUpdateToAll(hours: number): SubHours[] {
    const c = this.core;
    const out: SubHours[] = [];
    if (c === undefined) {
      return out;
    }
    let list: CoreSubscription[] = [];
    try {
      list = c.subscriptions();
    } catch (e) {
      return out;
    }
    for (const sub of list) {
      if (sub.autoUpdateHours > 0 && sub.autoUpdateHours !== hours) {
        try {
          c.setSubscriptionAutoUpdate(sub.id, hours);
          out.push(new SubHours(sub.id, sub.autoUpdateHours));
        } catch (e) {
          // 单个失败不阻断（越界值 SettingsStore 已拦）。
        }
      }
    }
    if (out.length > 0) {
      this.refreshSubs();
    }
    return out;
  }

  private restoreAutoUpdate(prev: SubHours[]): void {
    const c = this.core;
    if (c === undefined || prev.length === 0) {
      return;
    }
    for (const p of prev) {
      try {
        c.setSubscriptionAutoUpdate(p.id, p.hours);
      } catch (e) {
        // 尽力恢复。
      }
    }
    this.refreshSubs();
  }

  async storage(): Promise<StorageInfo> {
    const s = this.call(CoreCall.OTHER, (c: MobileCore) => c.storageInfo());
    let free = 0;
    try {
      free = await statfs.getFreeSize(this.coreDir);
    } catch (e) {
      free = 0;
    }
    const out: StorageInfo = { nodesBytes: s.nodesBytes, rulesBytes: s.rulesBytes, freeBytes: free };
    return out;
  }

  /** §16.g①：Asset 里的 `zephyr:<24>`，没有就生成并保存；存不进 → internal（调用方不开本地代理）。 */
  async localProxyCredential(): Promise<string> {
    try {
      return await this.creds().get();
    } catch (e) {
      throw new ZephyrError(ErrorCode.INTERNAL, 'credential store: ' + ZephyrError.from(e as Object).message);
    }
  }

  /** 换新密码；本地代理开着且要密码时随后热重载，失败把旧密码放回（§16.b③，运行中的内核还是旧的）。 */
  async resetLocalProxyCredential(): Promise<string> {
    const st = this.creds();
    let previous = '';
    let fresh = '';
    try {
      previous = await st.get();
      fresh = await st.reset();
    } catch (e) {
      throw new ZephyrError(ErrorCode.INTERNAL, 'credential store: ' + ZephyrError.from(e as Object).message);
    }
    const s = this.settingsState.value;
    if (s.localProxyEnabled && s.localProxyAuth) {
      try {
        await this.reloadIfRunning();
      } catch (e) {
        await st.restore(previous).catch(() => {});
        throw e as Error;
      }
    }
    return fresh;
  }

  // ── 9. 命令 ──────────────────────────────────────────────────────────────
  /** §16.d：与 Mock 同一套纯逻辑，场景与连接状态取自核心。 */
  async commandSuggestions(input: string): Promise<CommandSuggestion[]> {
    return MockCommands.suggest(input, this.sceneState.value, this.connection.value);
  }
}
