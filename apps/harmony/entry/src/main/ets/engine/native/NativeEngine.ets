import {
  CommandSuggestion, ConnectionInfo, ConnectionState, ConnectionStatus, ConnectionTrace, ErrorCode, ExitChange,
  ImportItem, ImportPayload, ImportPayloadKind, ImportSource, LATENCY_TIMEOUT, LatencyUpdate, LayerKind, LogLevel, LogLine,
  NodeDetail, NodeFilterPreview, NodeFunnel, NodeId, NodeIndex, NodePage, NodeQueryResult, NodeSummary, PolicyGroup,
  ProxyMode, RegionSection, RuleLayer, RuleStats, RuleTrace, ScanProgress, Scene, SceneException, SceneFailoverNotice,
  SceneKind, SceneSource, ServiceHealth, Settings, StorageInfo, Subscription, SubscriptionDiff, SubscriptionsSummary,
  TraceTarget, TrafficSample, UsageSummary, copySettings, defaultSettings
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
import { FetchedBody, SubscriptionFetch } from './SubscriptionFetch';
import type {
  ExitChange as CoreExitChange, FetchedSubscription, LayerKind as CoreLayerKind, MihomoClient, MobileCore,
  NodeFunnel as CoreNodeFunnel, NodeRow, ProxyMode as CoreProxyMode, RegionSection as CoreRegionSection,
  Scene as CoreScene, SceneApply, SceneKind as CoreSceneKind, SceneNodeFilter as CoreSceneNodeFilter,
  SceneSource as CoreSceneSource, Subscription as CoreSubscription, SubscriptionDiff as CoreSubscriptionDiff,
  TraceTarget as CoreTraceTarget
} from 'libcore_ohos.so';

/**
 * 经 core-ohos NAPI（libcore_ohos.so，M2 全量转发）的真实引擎，对照 Android core-engine CoreEngine.kt。
 *
 * 已下沉到核心：订阅（导入 / 拉取更新 / 预览 / 删除 / 设为生效 / runtimeConfigNotes）、节点库（索引 / 查询 / 分页 + 缓存延迟 /
 * 详情）、场景（列表 / 候选 / 预览与切换 / 来源 / 例外 / 4K 过滤 / 漏斗）、规则（统计 / 测试）、全局出口、覆写、
 * redactDiagnostic、parseImportPayload、storage、测速有效期。错误一律经 CoreErrors（契约 §16.b①）。
 *
 * 运行中内核（mihomo）相关：setMode / selectInGroup / testGroup / closeConnection / closeAll / setLogLevel 在已连接时
 * 经 MihomoClient（controller unix socket）转发；未连接时只改本地状态或报 not_running。流量、活动连接、最近主机、
 * 日志、策略组流、连接轨迹、测速、今日用量、本地代理凭据仍是桩（internal "not implemented: …"），留给 M1 后续步骤
 * （需要 VPN 扩展里的 libzmihomo.so 跑起来），见 docs/M1-native-engine.md。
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

  private constructor(bindings: CoreBindings | undefined, core: MobileCore | undefined, coreVersion: string,
    filesDir: string) {
    this.bindings = bindings;
    this.core = core;
    this.coreVersion = coreVersion;
    this.coreDir = NativeEngine.coreDirOf(filesDir);
    this.controllerSocket = filesDir + '/mihomo/ctl.sock';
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

  get coreLoaded(): boolean {
    return this.core !== undefined;
  }

  // ── helpers ──────────────────────────────────────────────────────────────
  private static notImplemented(method: string): ZephyrError {
    return new ZephyrError(ErrorCode.INTERNAL, 'not implemented: ' + method);
  }

  private static ni<T>(method: string): Promise<T> {
    return Promise.reject<T>(NativeEngine.notImplemented(method));
  }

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
      scenesRetested: d.scenesRetested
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
  }

  async disconnect(): Promise<void> {
    this.mihomo = undefined;
    const c: ConnectionState = {
      status: ConnectionStatus.DISCONNECTED,
      mode: this.connection.value.mode,
      globalNodeId: this.connection.value.globalNodeId
    };
    this.connection.value = c;
  }

  reportConnectFailure(error: ZephyrError): void {
    this.mihomo = undefined;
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

  /** 已连接时热切 mihomo 模式；未连接只记下，下次连接的 runtimeConfig 带上。 */
  async setMode(mode: ProxyMode): Promise<void> {
    const l = this.live();
    if (l !== undefined) {
      try {
        await l.setMode(NativeEngine.coreMode(mode));
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.OTHER);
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

  /** 核心记下全局出口；已连接时 selectInGroup("GLOBAL", member)（节点不在配置里需要重载，M1 后续）。 */
  async setGlobalNode(id: NodeId): Promise<ExitChange> {
    const preview = await this.previewGlobalChange(id);
    const a: SceneApply = this.call(CoreCall.NODE, (c: MobileCore) => c.setGlobalNode(id));
    const l = this.live();
    if (l !== undefined && !a.needsReload) {
      try {
        await l.selectInGroup(a.group, a.member);
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP);
      }
    }
    const st: ConnectionState = {
      status: this.connection.value.status,
      mode: this.connection.value.mode,
      since: this.connection.value.since,
      globalNodeId: id,
      network: this.connection.value.network,
      error: this.connection.value.error
    };
    this.connection.value = st;
    return preview;
  }

  // ── 2. 流量（需要运行中的 mihomo，M1 后续）────────────────────────────────
  traffic(): EventStream<TrafficSample> {
    return this.trafficEvents;
  }

  recentTraffic(seconds: number): Promise<TrafficSample[]> {
    return NativeEngine.ni<TrafficSample[]>('recentTraffic');
  }

  usageToday(): Promise<UsageSummary> {
    return NativeEngine.ni<UsageSummary>('usageToday');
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

  /** 核心记下选择；已连接且不需重载时热切（needsReload 的重载留给 M1 VPN 步骤）。 */
  async applySceneChange(sceneId: string, nodeId: NodeId): Promise<void> {
    const now = this.clock();
    const a = this.call(CoreCall.OTHER, (c: MobileCore) => c.applySceneChange(sceneId, nodeId, now));
    await this.selectLive(a);
    this.refreshScenes();
  }

  private async selectLive(a: SceneApply): Promise<void> {
    const l = this.live();
    if (l === undefined || a.needsReload) {
      return;
    }
    try {
      await l.selectInGroup(a.group, a.member);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.SELECT_IN_GROUP);
    }
  }

  sceneFailovers(): EventStream<SceneFailoverNotice> {
    return this.failoverEvents;
  }

  retestScene(sceneId: string): Promise<Scene> {
    return NativeEngine.ni<Scene>('retestScene');
  }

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

  async setSceneSource(sceneId: string, source: SceneSource): Promise<NodeSummary | undefined> {
    const now = this.clock();
    const a = this.call(CoreCall.OTHER, (c: MobileCore) => c.setSceneSource(sceneId, NativeEngine.coreSceneSource(source), now));
    if (a !== null) {
      await this.selectLive(a);
    }
    this.refreshScenes();
    const s = this.sceneState.value.find((x: Scene) => x.id === sceneId);
    return s !== undefined && s.selected.id >= BigInt(0) ? s.selected : undefined;
  }

  async setSceneException(sceneId: string, appId: string, nodeId?: NodeId): Promise<void> {
    this.call(CoreCall.OTHER, (c: MobileCore) => c.setSceneException(sceneId, appId, nodeId));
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
    this.call(CoreCall.SET_SCENE_NODE_FILTER, (c: MobileCore) => c.setSceneNodeFilter(sceneId, f));
    this.refreshScenes();
  }

  // ── 4. 策略组（v1 UI 不展示；运行中内核经 MihomoClient）──────────────────
  policyGroups(): StateStream<PolicyGroup[]> {
    return this.groups;
  }

  groupMembers(group: string, offset: number, limit: number): Promise<NodePage> {
    return NativeEngine.ni<NodePage>('groupMembers');
  }

  selectInGroup(group: string, nodeId: NodeId): Promise<void> {
    return NativeEngine.ni<void>('selectInGroup');
  }

  async testGroup(group: string): Promise<void> {
    const l = this.live();
    if (l === undefined) {
      throw new ZephyrError(ErrorCode.NOT_RUNNING, 'tunnel not running');
    }
    try {
      await l.testGroup(group, 'https://www.gstatic.com/generate_204', 5000);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.TEST_GROUP);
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

  /** §14.u / §14.w：隧道未连接走 TCP 握手、连接时走 zm_url_test，都需要 M1 后续的平台部分。 */
  testLatency(ids: NodeId[]): Promise<void> {
    return NativeEngine.ni<void>('testLatency');
  }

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
    return NativeEngine.sub(s);
  }

  private fetch(url: string): Promise<FetchedBody> {
    const b = this.bindings;
    if (b === undefined) {
      return Promise.reject<FetchedBody>(new ZephyrError(ErrorCode.CORE_CRASHED, 'libcore_ohos.so not packaged'));
    }
    return SubscriptionFetch.fetch(b, url, 'Zephyr/harmony clash.meta mihomo');
  }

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

  /** 拉取 + 核心更新；隧道运行中的重载（§16.f E33）留给 M1 VPN 步骤。 */
  async updateSubscription(id: string): Promise<SubscriptionDiff> {
    const got = await this.fetch(this.fetchUrl(id));
    const fetched: FetchedSubscription = { body: got.body, userinfo: got.userinfo, nowMillis: this.clock() };
    const d = await this.callAsync(CoreCall.UPDATE_SUBSCRIPTION,
      (c: MobileCore) => c.updateSubscription(id, fetched, undefined));
    this.afterLibraryChange();
    return NativeEngine.diff(d);
  }

  async updateAll(): Promise<SubscriptionDiff[]> {
    const ids = this.refreshSubs().filter((s: Subscription) => s.url !== undefined).map((s: Subscription) => s.id);
    const out: SubscriptionDiff[] = [];
    for (const id of ids) {
      try {
        out.push(await this.updateSubscription(id));
      } catch (e) {
        // 单个失败不影响其余（同 Android updateAll）。
      }
    }
    return out;
  }

  async deleteSubscription(id: string): Promise<void> {
    await this.callAsync(CoreCall.OTHER, (c: MobileCore) => c.deleteSubscription(id));
    this.afterLibraryChange();
  }

  /** §22.a：核心移到第一位并同步第 2 层规则（节点库不重建）。运行中重写配置 + reload 留给 M1 VPN 步骤。 */
  async setActiveSubscription(id: string): Promise<Subscription[]> {
    const list = await this.callAsync(CoreCall.OTHER, (c: MobileCore) => c.setActiveSubscription(id));
    const out = list.map((s: CoreSubscription) => NativeEngine.sub(s));
    this.subs.value = out;
    this.refreshScenes();
    return out;
  }

  async runtimeConfigNotes(subscriptionId: string): Promise<string[]> {
    return this.call(CoreCall.OTHER, (c: MobileCore) => c.runtimeConfigNotes(subscriptionId));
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

  recentHosts(limit: number): EventStream<ConnectionInfo[]> {
    return this.hostEvents;
  }

  connectionTrace(host: string): Promise<ConnectionTrace> {
    return NativeEngine.ni<ConnectionTrace>('connectionTrace');
  }

  /** 契约 §13：核心记下覆写（改完需重载，运行中重载留给 M1 VPN 步骤）。 */
  async overrideHost(host: string, target: TraceTarget, sceneId: string | undefined, persistent: boolean): Promise<void> {
    this.call(CoreCall.OVERRIDE_HOST, (c: MobileCore) => c.overrideHost(host, NativeEngine.coreTarget(target), sceneId, persistent));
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

  /** 设置落盘由 SettingsStore 负责；这里同步核心的测速有效期（§15.e）。运行中热重载（E15）留给 M1 VPN 步骤。 */
  async updateSettings(patch: Settings): Promise<void> {
    const s = copySettings(patch);
    this.settingsState.value = s;
    this.applyTtl(s);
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

  localProxyCredential(): Promise<string> {
    return NativeEngine.ni<string>('localProxyCredential');
  }

  resetLocalProxyCredential(): Promise<string> {
    return NativeEngine.ni<string>('resetLocalProxyCredential');
  }

  // ── 9. 命令 ──────────────────────────────────────────────────────────────
  /** §16.d：与 Mock 同一套纯逻辑，场景与连接状态取自核心。 */
  async commandSuggestions(input: string): Promise<CommandSuggestion[]> {
    return MockCommands.suggest(input, this.sceneState.value, this.connection.value);
  }
}
