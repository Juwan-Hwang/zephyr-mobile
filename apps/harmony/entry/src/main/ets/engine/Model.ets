/*
 * ArkTS 版 contract/zephyr-engine.md（v0 → v0.4）数据类型，对照 Android core-engine Model.kt / iOS ZephyrKit。
 * 单位：时间 = 毫秒 Unix 时间戳，速率 = 字节/秒，流量 = 字节，延迟 = 毫秒（undefined = 未测，-1 = 超时）。
 * 枚举值 = 契约序列化名（snake_case），JSON 与 core-ohos 直接互通。
 * NodeId 用 bigint：真实核心的指纹是完整 64 位 xxh3（超过 2^53），core-ohos 以 BigInt 传（docs/M2-core-ohos.md）；
 * Mock 的 id = region * 1e8 + index 仍在 2^53 以内，只是同样包成 bigint。
 */

export type NodeId = bigint;

export const LATENCY_TIMEOUT: number = -1;

// ── 1. 连接 ──────────────────────────────────────────────────────────────
export enum ConnectionStatus {
  DISCONNECTED = 'disconnected',
  CONNECTING = 'connecting',
  CONNECTED = 'connected',
  DISCONNECTING = 'disconnecting',
  FAILED = 'failed'
}

export enum ProxyMode {
  RULE = 'rule',
  GLOBAL = 'global',
  DIRECT = 'direct'
}

export enum NetworkKind {
  WIFI = 'wifi',
  CELLULAR = 'cellular',
  ETHERNET = 'ethernet',
  OTHER = 'other'
}

export enum ErrorCode {
  NOT_RUNNING = 'not_running',
  VPN_PERMISSION_DENIED = 'vpn_permission_denied',
  NETWORK_UNAVAILABLE = 'network_unavailable',
  SUBSCRIPTION_INVALID = 'subscription_invalid',
  SUBSCRIPTION_FETCH_FAILED = 'subscription_fetch_failed',
  NODE_NOT_FOUND = 'node_not_found',
  SCENE_NOT_FOUND = 'scene_not_found',
  GROUP_NOT_FOUND = 'group_not_found',
  RULE_INPUT_INVALID = 'rule_input_invalid',
  CORE_CRASHED = 'core_crashed',
  STORAGE_FULL = 'storage_full',
  CANCELLED = 'cancelled',
  STALE_TOKEN = 'stale_token',
  SUBSCRIPTION_NOT_FOUND = 'subscription_not_found',
  INTERNAL = 'internal',
  /** §26.e：覆写脚本语法 / 沙箱 / 运行失败；类别（OverrideScriptErrorKind）由平台本地化。 */
  OVERRIDE_INVALID = 'override_invalid'
}

/** 契约 §0.5：文案不由引擎给，UI 按 code 本地化；message 只进日志。 */
export interface ZephyrErrorInfo {
  code: ErrorCode;
  message: string;
}

export interface NetworkInfo {
  kind: NetworkKind;
  name?: string;
  trusted: boolean;
}

export interface ConnectionState {
  status: ConnectionStatus;
  mode: ProxyMode;
  since?: number;
  globalNodeId?: NodeId;
  network?: NetworkInfo;
  error?: ZephyrErrorInfo;
}

// ── 2. 流量 ──────────────────────────────────────────────────────────────
export interface TrafficSample {
  at: number;
  upBps: number;
  downBps: number;
}

export interface UsageSummary {
  todayBytes: number;
  regionsToday: number;
  onlineMillisToday: number;
  fastestLatencyMs?: number;
  hourly: number[];
}

// ── 3. 场景 ──────────────────────────────────────────────────────────────
export enum SceneKind {
  AI = 'ai',
  VIDEO = 'video',
  OTHER = 'other',
  CUSTOM = 'custom'
}

export enum SceneSource {
  AUTO = 'auto',
  MANUAL = 'manual',
  SUBSCRIPTION_GROUP = 'subscription_group'
}

export interface NodeSummary {
  id: NodeId;
  name: string;
  region: string;
  city?: string;
  carrier?: string;
  tag?: string;
  protocol: string;
  multiplier?: number;
  latencyMs?: number;
}

export interface SceneException {
  app: string;
  appId: string;
  node: NodeSummary;
}

export interface ServiceHealth {
  appId: string;
  name: string;
  ok: boolean;
  checkedAt: number;
}

export interface Scene {
  id: string;
  kind: SceneKind;
  name: string;
  available: number;
  selected: NodeSummary;
  exitIp?: string;
  source: SceneSource;
  testedAt?: number;
  note?: string;
  exceptions: SceneException[];
  services: ServiceHealth[];
  /** §15.h：'uhd' = 只用 4K 节点；undefined = 全部。 */
  nodeFilter?: string;
}

export interface ExitChange {
  sceneId?: string;
  fromRegion: string;
  fromIp?: string;
  toRegion: string;
  toIp?: string;
  affectedApps: string[];
  unchangedApps: string[];
}

/**
 * 契约 v0.2「场景自动切换」+ §14.y（同 iOS SceneFailoverNotice / Android CoreEngine.failovers）：一轮出口探测里某场景的已选节点无响应。
 * switchedTo 为空 = 未自动切换（AI 场景，出口 IP 只能由用户确认后更改），只提示；否则核心已在热备内切换，previousNodeId 用于撤销。
 */
export interface SceneFailoverNotice {
  sceneId: string;
  sceneName: string;
  failedNode: string;
  switchedTo?: string;
  previousNodeId?: NodeId;
}

/** §15.h 场景节点过滤：允许值只有 'uhd'（只用 4K 节点）；undefined = 不过滤。 */
export const SCENE_NODE_FILTER_UHD: string = 'uhd';

/** §15.h previewSceneNodeFilter 的结果。 */
export interface NodeFilterPreview {
  /** 候选中满足过滤的个数（“14 个支持 4K”）。 */
  matching: number;
  /** 不加过滤时的候选个数（“22 个中”），与 Scene.available 同口径。 */
  total: number;
  /** 当前地区节点库中满足过滤的个数（不看测速）；0 = 根本没有 4K 节点。 */
  poolMatching: number;
  /** 当前节点满足过滤，或场景尚未选节点。 */
  currentKept: boolean;
  /** currentKept=false 时满足过滤的最快候选；没有已测候选时 undefined。 */
  suggested?: NodeSummary;
  /** = previewSceneChange(sceneId, suggested.id)。 */
  change?: ExitChange;
}

/** §15.d 平台本地扫描进度。 */
export interface ScanProgress {
  done: number;
  total: number;
}

/** §15.c 场景漏斗。 */
export interface NodeFunnel {
  sourceCount: number;
  poolSize: number;
  tested: number;
  reachable: number;
  underThreshold: number;
  thresholdMs: number;
}

// ── 4. 策略组 ────────────────────────────────────────────────────────────
export enum GroupType {
  SELECT = 'select',
  URL_TEST = 'url_test',
  FALLBACK = 'fallback',
  LOAD_BALANCE = 'load_balance',
  RELAY = 'relay'
}

export interface PolicyGroup {
  name: string;
  type: GroupType;
  selected?: string;
  memberCount: number;
  testedAt?: number;
}

// ── 5. 节点库 ────────────────────────────────────────────────────────────
export interface RegionSection {
  region: string;
  name: string;
  count: number;
  /** 含分区头行 */
  rowOffset: number;
}

export interface NodeIndex {
  total: number;
  sections: RegionSection[];
  testedCount: number;
}

export interface NodeQueryResult {
  query: string;
  total: number;
  sections: RegionSection[];
  highlights: string[];
  tookMicros: number;
  token: number;
}

export interface NodePage {
  rows: NodeSummary[];
  offset: number;
  total: number;
}

export interface LatencyUpdate {
  id: NodeId;
  latencyMs: number;
  at: number;
}

export interface NodeDetail {
  summary: NodeSummary;
  server: string;
  port: number;
  subscription: string;
  extra: Record<string, string>;
  latencyMs?: number;
  latencyAt?: number;
}

// ── 5b. 解锁检测（契约 §24）────────────────────────────────────────────────
export enum UnlockVerdict {
  AVAILABLE = 'available',
  RESTRICTED = 'restricted',
  /** 如 Netflix 仅自制剧。 */
  PARTIAL = 'partial',
  /** 挑战页 / WAF / 限流 / 网络错误 / 超时：说明不了地区。 */
  UNDETERMINED = 'undetermined'
}

/** 由强到弱；officialList = 服务边缘报的国家对照官方支持列表。 */
export enum UnlockBasis {
  SERVICE_RESPONSE = 'service_response',
  OFFICIAL_LIST = 'official_list',
  INFERRED = 'inferred',
  NONE = 'none'
}

export enum UnlockCategory {
  AI = 'ai',
  STREAMING = 'streaming'
}

export interface UnlockSpec {
  id: string;
  name: string;
  category: UnlockCategory;
  surface: string;
}

/** "GET api.openai.com/v1/models" / "401 {…}"，核心已截断；公开服务的地址与状态码，不含凭据。 */
export interface UnlockEvidence {
  request: string;
  observed: string;
}

export interface UnlockResult {
  id: string;
  name: string;
  category: UnlockCategory;
  surface: string;
  verdict: UnlockVerdict;
  basis: UnlockBasis;
  /** ISO 3166-1 alpha-2。 */
  region?: string;
  /** 服务给的原因，或无判定的原因（timeout / google_sorry）。 */
  reason?: string;
  /** 提示语的稳定键（codex_inherits_api 等），按 unlock_note_<键> 翻译。 */
  noteKey?: string;
  evidence: UnlockEvidence[];
  elapsedMs: number;
  /** 规则最近一次在真实出口上确认的日期 YYYY-MM-DD。 */
  verifiedAt: string;
  /** 规则可能已过期：弱化显示。 */
  ruleStale: boolean;
}

/** 目录里的一项 + 它的结果（没有为 undefined）。 */
export interface UnlockRow {
  id: string;
  name: string;
  category: UnlockCategory;
  result?: UnlockResult;
}

/** 常见原因的短标签（同 Android unlockReasonRes）；undefined = 只在详情里显示原文。 */
export enum UnlockReason {
  ORIGINALS = 'originals',
  TIMEOUT = 'timeout',
  BLOCKED = 'blocked',
  NETWORK = 'network'
}

/** §24.c zm_probe_listener_open 的成功返回。 */
export interface ProbeListener {
  id: string;
  port: number;
  user: string;
  pass: string;
}

/** 一次检测的取消句柄：关闭弹层 / 换节点时 cancel()，引擎随之取消 UnlockRunner（粘性，一次一用）。 */
export class UnlockTicket {
  private done: boolean = false;
  private hooks: (() => void)[] = [];

  get cancelled(): boolean {
    return this.done;
  }

  onCancel(f: () => void): void {
    if (this.done) {
      f();
      return;
    }
    this.hooks.push(f);
  }

  cancel(): void {
    if (this.done) {
      return;
    }
    this.done = true;
    const hs = this.hooks;
    this.hooks = [];
    for (const h of hs) {
      try {
        h();
      } catch (e) {
        // 取消路径不抛
      }
    }
  }
}

const UNLOCK_NOTE_KEYS: string[] = [
  'codex_inherits_api', 'ios_datacenter', 'api_outside_list_ban', 'api_outside_list', 'claude_code_install',
  'gemini_google_country', 'gemini_api_no_key', 'antigravity_account', 'github_trade', 'xai_refusal', 'grok_inferred',
  'cursor_vendors', 'tiktok_store'
];
const UNLOCK_BLOCKED: string[] = ['cf_challenge', 'google_sorry', 'waf'];

/** §24 纯逻辑，对照 Android `UnlockResults` / `UnlockMapping` / UnlockPanel 的 unlockRows / unlockReasonRes。 */
export class Unlocks {
  /** 监听空闲关闭时限：检测远在此前结束，调用方崩了也不会久留。 */
  static readonly IDLE_MS: number = 60000;
  /** 超过这么久的结果不显示（核心仍保留）。 */
  static readonly MAX_AGE_MS: number = 7 * 24 * 60 * 60 * 1000;

  /** §24.d：弱于服务自己回答的一律标「推断」。 */
  static inferred(r: UnlockResult): boolean {
    return r.basis === UnlockBasis.OFFICIAL_LIST || r.basis === UnlockBasis.INFERRED;
  }

  /** §24.b：recordUnlock 整体覆盖，只跑了部分 id 时先合并：新结果按 id 覆盖旧的，顺序按目录（目录外的保持相对顺序排最后）。 */
  static merge(previous: UnlockResult[], fresh: UnlockResult[], catalog: UnlockSpec[]): UnlockResult[] {
    const byId = new Map<string, UnlockResult>();
    const order: string[] = [];
    for (const r of previous.concat(fresh)) {
      if (!byId.has(r.id)) {
        order.push(r.id);
      }
      byId.set(r.id, r);
    }
    const rank = new Map<string, number>();
    catalog.forEach((s: UnlockSpec, i: number) => {
      rank.set(s.id, i);
    });
    const idx = order.map((id: string, i: number): number[] => [rank.get(id) ?? Number.MAX_SAFE_INTEGER, i]);
    idx.sort((a: number[], b: number[]) => a[0] !== b[0] ? a[0] - b[0] : a[1] - b[1]);
    return idx.map((p: number[]): UnlockResult => byId.get(order[p[1]])!);
  }

  /** 目录顺序；目录里已没有的结果（旧核心的 id）排在最后。 */
  static rows(catalog: UnlockSpec[], results: UnlockResult[]): UnlockRow[] {
    const byId = new Map<string, UnlockResult>();
    for (const r of results) {
      byId.set(r.id, r);
    }
    const ids = new Set<string>();
    const out: UnlockRow[] = [];
    for (const s of catalog) {
      ids.add(s.id);
      const row: UnlockRow = { id: s.id, name: s.name, category: s.category, result: byId.get(s.id) };
      out.push(row);
    }
    for (const r of results) {
      if (!ids.has(r.id)) {
        const row: UnlockRow = { id: r.id, name: r.name, category: r.category, result: r };
        out.push(row);
      }
    }
    return out;
  }

  static reason(r: UnlockResult): UnlockReason | undefined {
    if (r.reason === undefined) {
      return undefined;
    }
    const why = r.reason.toLowerCase();
    if (why === 'originals_only') {
      return UnlockReason.ORIGINALS;
    }
    if (r.verdict !== UnlockVerdict.UNDETERMINED) {
      return undefined;
    }
    if (why.indexOf('timeout') >= 0 || why.indexOf('timed out') >= 0) {
      return UnlockReason.TIMEOUT;
    }
    if (UNLOCK_BLOCKED.indexOf(why) >= 0 || why.indexOf('challenge') >= 0) {
      return UnlockReason.BLOCKED;
    }
    if (why.startsWith('connect') || why.indexOf('connection') >= 0 || why.indexOf('dns') >= 0) {
      return UnlockReason.NETWORK;
    }
    return undefined;
  }

  /** copy-3.0 §24 unlock_pending_note 脚注：有任一结果待定（挑战页 / WAF / 限流 / 网络错误 / 超时）时显示（同 iOS）。 */
  static hasPending(results: UnlockResult[]): boolean {
    return results.some((r: UnlockResult) => r.verdict === UnlockVerdict.UNDETERMINED);
  }

  /** 检测走隧道里的核心：未连接时「检测」置灰、副标题写 unlock_needs_connection（同 iOS UnlockPhase.needsConnection）。 */
  static canRun(connected: boolean, running: boolean): boolean {
    return connected && !running;
  }

  /** 有对应译文的 noteKey（新核心的未知键不显示）。 */
  static knownNote(key: string | undefined): boolean {
    return key !== undefined && UNLOCK_NOTE_KEYS.indexOf(key) >= 0;
  }

  /** 行可展开（= 按钮语义 + 显示 / 隐藏详情的无障碍标签）：有结果、不在检测中、且有详情（同 Android zPressable 条件）。 */
  static expandable(r: UnlockResult | undefined, running: boolean): boolean {
    return r !== undefined && !running && Unlocks.hasDetails(r);
  }

  /** 行可展开：有提示、有证据，或有没短标签的原因原文。 */
  static hasDetails(r: UnlockResult): boolean {
    return Unlocks.knownNote(r.noteKey) || r.evidence.length > 0 || (r.reason !== undefined && Unlocks.reason(r) === undefined);
  }

  /** `{"id","port","user","pass"}` 或 `{"error":"…"}`（§24.c）；不完整 / 错误 → undefined，error 写进 why[0]。 */
  static listener(text: string, why?: string[]): ProbeListener | undefined {
    let o: Record<string, Object> | undefined = undefined;
    try {
      o = JSON.parse(text) as Record<string, Object>;
    } catch (e) {
      o = undefined;
    }
    if (o === undefined || o === null || typeof o !== 'object') {
      why?.push('bad answer');
      return undefined;
    }
    const err = o['error'];
    if (typeof err === 'string') {
      why?.push(err);
      return undefined;
    }
    const id = o['id'];
    const port = o['port'];
    const user = o['user'];
    const pass = o['pass'];
    if (typeof id !== 'string' || id.length === 0 || typeof port !== 'number' || !Number.isInteger(port) || port < 1 ||
      port > 65535 || typeof user !== 'string' || typeof pass !== 'string') {
      why?.push('incomplete answer');
      return undefined;
    }
    const l: ProbeListener = { id: id, port: port, user: user, pass: pass };
    return l;
  }

  /** §24.b proxyUrl：socks5h（域名在节点出口解析）。 */
  static proxyUrl(l: ProbeListener): string {
    return 'socks5h://' + encodeURIComponent(l.user) + ':' + encodeURIComponent(l.pass) + '@127.0.0.1:' + String(l.port);
  }
}

// ── 6. 规则 ──────────────────────────────────────────────────────────────
export enum LayerKind {
  OVERRIDE = 'override',
  SUBSCRIPTION = 'subscription',
  DOMAIN = 'domain',
  IP = 'ip'
}

export interface RuleLayer {
  index: number;
  kind: LayerKind;
  name: string;
  count: number;
  note: string;
  updatedAt?: number;
}

export interface RuleStats {
  total: number;
  layers: RuleLayer[];
  compiled: boolean;
  diskBytes: number;
}

export interface RuleTrace {
  input: string;
  isIp: boolean;
  /** undefined = 落到 MATCH */
  layerIndex?: number;
  rule: string;
  ruleNo?: number;
  policy: string;
  scene?: Scene;
  exitIp?: string;
  tookMicros: number;
}

/** 脚本保存失败的提示种类（OverrideScripts.saveFailure）。 */
export enum OverrideSaveFailure {
  KIND = 'kind',
  RELOAD = 'reload',
  GENERIC = 'generic'
}

/**
 * 编辑器里异步操作的代次：每次开始拿一个票，取消 / 关闭弹层时作废全部旧票，回调先 isCurrent 再继续
 * （§26.g：试运行通过后才保存，用户在试运行期间点了取消就不能再保存）。
 */
export class EditorEpoch {
  private n: number = 0;

  /** 开始一次操作，返回它的票。 */
  begin(): number {
    this.n += 1;
    return this.n;
  }

  /** 作废所有进行中的操作。 */
  cancel(): void {
    this.n += 1;
  }

  isCurrent(ticket: number): boolean {
    return ticket === this.n;
  }
}

/** 试运行没能开始时的提示种类（OverrideScripts.testFailure，同 Android testErrorText）。 */
export enum OverrideTestFailure {
  /** 拿不到样本（拉取失败 / 本地配置没有缓存正文 / 订阅不在了）→ subs_script_test_no_sample。 */
  NO_SAMPLE = 'no_sample',
  /** override_invalid 且读得出类别 → subs_script_test_failed(类别)。 */
  KIND = 'kind',
  GENERIC = 'generic'
}

/** 契约 §26.a `OverrideScriptErrorKind`（序列化名）。 */
export enum OverrideScriptErrorKind {
  SYNTAX = 'syntax',
  RUNTIME = 'runtime',
  TIMEOUT = 'timeout',
  MEMORY = 'memory',
  BAD_RETURN = 'bad_return',
  REJECTED = 'rejected',
  TOO_LARGE = 'too_large',
  INVALID_OUTPUT = 'invalid_output',
  UNSUPPORTED = 'unsupported'
}

/** §26.a。message 是脚本 log.* 的原文（只显示在脚本页的折叠错误里）。 */
export interface OverrideScriptLog {
  level: string;
  message: string;
}

/** §26.a（平台只取 UI 用到的字段；message 为引擎原文，只进日志）。 */
export interface OverrideScriptRun {
  ok: boolean;
  error?: OverrideScriptErrorKind;
  message?: string;
  logs: OverrideScriptLog[];
  ignoredKeys: string[];
  durationMs: number;
  nodeCount: number;
  /** §26.g：相对脚本输入（原始正文）的节点增减 / 规则变化；只有试运行与成功物化时有。 */
  diff?: SubscriptionDiff;
}

const OVERRIDE_KINDS: OverrideScriptErrorKind[] = [
  OverrideScriptErrorKind.SYNTAX, OverrideScriptErrorKind.RUNTIME, OverrideScriptErrorKind.TIMEOUT,
  OverrideScriptErrorKind.MEMORY, OverrideScriptErrorKind.BAD_RETURN, OverrideScriptErrorKind.REJECTED,
  OverrideScriptErrorKind.TOO_LARGE, OverrideScriptErrorKind.INVALID_OUTPUT, OverrideScriptErrorKind.UNSUPPORTED
];

/** §26 纯逻辑，对照 Android `OverrideScriptErrorKind.fromMessage`。 */
export class OverrideScripts {
  static readonly PREFIX: string = 'override_invalid:';
  /** 编辑器空白时的占位（同 Android PLACEHOLDER）。 */
  static readonly PLACEHOLDER: string = 'function main(config) {\n  return config\n}';
  /** 跳过卡片里最多显示的 warn / error 行数。 */
  static readonly LOG_LINES: number = 5;
  /** 试运行卡片里最多显示的日志行数（同 Android TEST_LOG_LINES）。 */
  static readonly TEST_LOG_LINES: number = 20;

  static kind(raw: string | undefined | null): OverrideScriptErrorKind | undefined {
    if (raw === undefined || raw === null) {
      return undefined;
    }
    for (const k of OVERRIDE_KINDS) {
      if (k === raw) {
        return k;
      }
    }
    return undefined;
  }

  /** `override_invalid: <类别>: <原文>`（前面可能还有 core-ohos 的 `Invalid: `）→ 类别；没有 → undefined。 */
  static kindFromMessage(message: string | undefined): OverrideScriptErrorKind | undefined {
    if (message === undefined) {
      return undefined;
    }
    const at = message.indexOf(OverrideScripts.PREFIX);
    if (at < 0) {
      return undefined;
    }
    const rest = message.substring(at + OverrideScripts.PREFIX.length).trim();
    const i = rest.indexOf(':');
    return OverrideScripts.kind((i < 0 ? rest : rest.substring(0, i)).trim());
  }

  /** 跳过卡片：最近的 warn / error 行（最多 LOG_LINES 条，按原顺序）。 */
  static problemLines(run: OverrideScriptRun): OverrideScriptLog[] {
    const lines = run.logs.filter((l: OverrideScriptLog) => l.level === 'error' || l.level === 'warn');
    return lines.slice(Math.max(0, lines.length - OverrideScripts.LOG_LINES));
  }

  /**
   * 保存失败说什么（同 Android saveErrorText）：override_invalid 且读得出类别 → 该类别；override_invalid 读不出 → 通用；
   * core_crashed（重载失败，已回滚）→「未能应用更改」；其余通用。
   */
  static saveFailure(code: ErrorCode, message: string): OverrideSaveFailure {
    if (code === ErrorCode.OVERRIDE_INVALID) {
      return OverrideScripts.kindFromMessage(message) !== undefined ? OverrideSaveFailure.KIND : OverrideSaveFailure.GENERIC;
    }
    return code === ErrorCode.CORE_CRASHED ? OverrideSaveFailure.RELOAD : OverrideSaveFailure.GENERIC;
  }

  /** warn / error 行（试运行卡片标红）。 */
  static isProblem(l: OverrideScriptLog): boolean {
    return l.level === 'error' || l.level === 'warn';
  }

  /** 试运行卡片：最近的 TEST_LOG_LINES 行（全部级别，按原顺序）。 */
  static testLines(run: OverrideScriptRun): OverrideScriptLog[] {
    return run.logs.slice(Math.max(0, run.logs.length - OverrideScripts.TEST_LOG_LINES));
  }

  /** 试运行失败卡片的类别：引擎没给（或不认识）时按 runtime（同 Android）。 */
  static testKind(run: OverrideScriptRun): OverrideScriptErrorKind {
    return run.error ?? OverrideScriptErrorKind.RUNTIME;
  }

  /** 试运行卡片的增减行：只在通过且有 diff 时显示。 */
  static testDiff(run: OverrideScriptRun): SubscriptionDiff | undefined {
    return run.ok ? run.diff : undefined;
  }

  /**
   * 试运行没能开始时说什么（同 Android testErrorText）：拿不到样本 → NO_SAMPLE；override_invalid 读得出类别 → KIND；其余通用。
   */
  static testFailure(code: ErrorCode, message: string): OverrideTestFailure {
    switch (code) {
      case ErrorCode.SUBSCRIPTION_INVALID:
      case ErrorCode.SUBSCRIPTION_FETCH_FAILED:
      case ErrorCode.NETWORK_UNAVAILABLE:
      case ErrorCode.SUBSCRIPTION_NOT_FOUND:
        return OverrideTestFailure.NO_SAMPLE;
      case ErrorCode.OVERRIDE_INVALID:
        return OverrideScripts.kindFromMessage(message) !== undefined ? OverrideTestFailure.KIND : OverrideTestFailure.GENERIC;
      default:
        return OverrideTestFailure.GENERIC;
    }
  }

  /** 本地配置（没有来源）且缓存出现之前导入、没有试运行样本时 testOverrideScript 的错误信息。 */
  static readonly LOCAL_NO_SAMPLE: string = 'local profile: no sample';

  /**
   * 试运行拿不到样本、但仍可直接保存：只有“本地配置没有缓存正文”这一种（没有来源可拉）。核心 setOverrideScript 对已装的
   * 原始正文执行，失败什么都不改（override_invalid），所以跳过预览不会写坏东西；其它失败（拉取失败等）照旧不保存。
   */
  static saveWithoutTest(code: ErrorCode, message: string): boolean {
    return code === ErrorCode.SUBSCRIPTION_INVALID && message === OverrideScripts.LOCAL_NO_SAMPLE;
  }

  /** 保存按钮：空白 = 直接清除（不试运行）；其余先试运行，通过才保存（同 Android onAction）。 */
  static saveNeedsTest(source: string): boolean {
    return OverrideScripts.normalized(source) !== undefined;
  }

  /** 保存用的源码：空白 = 清除（undefined）。 */
  static normalized(source: string | undefined): string | undefined {
    return source === undefined || source.trim().length === 0 ? undefined : source;
  }
}

// ── 7. 订阅 ──────────────────────────────────────────────────────────────
export interface SubscriptionDiff {
  addedNodes: number;
  removedNodes: number;
  ruleChanges: number;
  overridesKept: boolean;
  scenesRetested: boolean;
  /** §29.b：生效正文变了（按 YAML 结构比较；首次导入恒 true）。Mock 不填。 */
  contentChanged?: boolean;
  /** §29.b：该订阅是生效订阅（列表第一个）。 */
  isActive?: boolean;
}

export interface Subscription {
  id: string;
  name: string;
  url?: string;
  nodeCount: number;
  usedBytes?: number;
  totalBytes?: number;
  remainingBytes?: number;
  expiresAt?: number;
  updatedAt?: number;
  autoUpdateHours: number;
  lastDiff?: SubscriptionDiff;
}

export interface SubscriptionsSummary {
  count: number;
  totalNodes: number;
}

export enum ImportSource {
  URL = 'url',
  CLIPBOARD = 'clipboard',
  QR = 'qr',
  FILE = 'file'
}

// ── 8. 连接、日志、设置 ──────────────────────────────────────────────────
export interface ConnectionInfo {
  id: string;
  host: string;
  app?: string;
  scene?: string;
  node: string;
  upBytes: number;
  downBytes: number;
  startedAt: number;
}

export enum LogLevel {
  DEBUG = 'debug',
  INFO = 'info',
  WARNING = 'warning',
  ERROR = 'error'
}

export function logLevelRank(l: LogLevel): number {
  switch (l) {
    case LogLevel.DEBUG:
      return 0;
    case LogLevel.INFO:
      return 1;
    case LogLevel.WARNING:
      return 2;
    default:
      return 3;
  }
}

export interface LogLine {
  at: number;
  level: LogLevel;
  message: string;
}

export enum Accent {
  BLUE = 'blue',
  GREEN = 'green',
  ORANGE = 'orange',
  PINK = 'pink'
}

export enum Appearance {
  SYSTEM = 'system',
  DARK = 'dark',
  LIGHT = 'light'
}

export enum TunStack {
  SYSTEM = 'system',
  GVISOR = 'gvisor',
  MIXED = 'mixed'
}

export interface DnsSettings {
  fakeIp: boolean;
  nameservers: string[];
  fallback: string[];
  ipv6: boolean;
}

export interface TunSettings {
  stack: TunStack;
  mtu: number;
  ipv6: boolean;
  /** 移动端无效（§16.a⑦），不展示，只为旧数据可解码。 */
  strictRoute: boolean;
}

export interface Settings {
  onDemand: boolean;
  trustedWifi: string[];
  disconnectOnTrusted: boolean;
  localProxyEnabled: boolean;
  localProxyPort: number;
  localProxyAuth: boolean;
  testOnWifiOnly: boolean;
  latencyTtlHours: number;
  autoUpdateHours: number;
  updateOnWifiOnly: boolean;
  showChangesBeforeUpdate: boolean;
  dns: DnsSettings;
  tun: TunSettings;
  accent: Accent;
  appearance: Appearance;
  shareDiagnostics: boolean;
  /** §28.d：WebRTC 防泄漏（规则最前面让 STUN UDP 3478 / 19302 走代理），默认关，运行中热重载。 */
  webrtcLeakProtection: boolean;
  /**
   * §27.a：所选内核，按用户（或从别的设备恢复的备份）原样保存。本构建没有的内核按 mihomo 运行（Kernels.effective），
   * 不改写该值；鸿蒙 3.0 只有 mihomo（§27.b），设置页只在存的值不可用时出一行说明。
   */
  kernel: KernelKind;
}

/** §27.a `KernelKind`：序列化名 mihomo / singbox；读入时把桌面写法 sing-box 视为 singbox。 */
export enum KernelKind {
  MIHOMO = 'mihomo',
  SINGBOX = 'singbox'
}

/** §27.a / §27.b 内核选择的纯逻辑，对照 Android `Kernels.kt`。 */
export class Kernels {
  /** 鸿蒙 3.0 只上 mihomo（§27.b / §27.g：build-mihomo.sh 对 ohos + sing-box 直接报错）。 */
  static available(): KernelKind[] {
    return [KernelKind.MIHOMO];
  }

  static parse(raw: string | undefined): KernelKind | undefined {
    if (raw === undefined) {
      return undefined;
    }
    const v = raw.trim().toLowerCase();
    if (v === 'mihomo') {
      return KernelKind.MIHOMO;
    }
    if (v === 'singbox' || v === 'sing-box') {
      return KernelKind.SINGBOX;
    }
    return undefined;
  }

  /** 连接时实际用的内核：所选的在本构建里有就用它，否则 mihomo。 */
  static effective(selected: KernelKind, available: KernelKind[]): KernelKind {
    return available.indexOf(selected) >= 0 ? selected : KernelKind.MIHOMO;
  }

  /** 所选内核本设备没有、按 mihomo 运行：设置页显示 settings_kernel_unavailable。 */
  static fellBack(selected: KernelKind, available: KernelKind[]): boolean {
    return available.indexOf(selected) < 0;
  }

  /** 产品名，不翻译。 */
  static displayName(k: KernelKind): string {
    return k === KernelKind.SINGBOX ? 'sing-box' : 'mihomo';
  }
}

/** §16.c 首次安装默认值（Release 与 Mock 相同；演示值如 trustedWifi=["家"] 不进这里）。 */
export function defaultSettings(): Settings {
  const s: Settings = {
    onDemand: true,
    trustedWifi: [],
    disconnectOnTrusted: true,
    localProxyEnabled: false,
    localProxyPort: 7890,
    localProxyAuth: true,
    testOnWifiOnly: true,
    latencyTtlHours: 24,
    autoUpdateHours: 12,
    updateOnWifiOnly: true,
    showChangesBeforeUpdate: false,
    dns: {
      fakeIp: true,
      nameservers: ['https://dns.alidns.com/dns-query', 'https://doh.pub/dns-query'],
      fallback: [],  // 契约 v0.11 §23.a：默认空
      ipv6: false
    },
    tun: { stack: TunStack.GVISOR, mtu: 9000, ipv6: false, strictRoute: true },
    accent: Accent.BLUE,
    appearance: Appearance.SYSTEM,
    shareDiagnostics: false,
    webrtcLeakProtection: false,
    kernel: KernelKind.MIHOMO
  };
  return s;
}

/** 浅拷贝 + 嵌套对象拷贝，供“全量写回”式 updateSettings 使用。 */
export function copySettings(s: Settings): Settings {
  const c: Settings = {
    onDemand: s.onDemand,
    trustedWifi: s.trustedWifi.slice(),
    disconnectOnTrusted: s.disconnectOnTrusted,
    localProxyEnabled: s.localProxyEnabled,
    localProxyPort: s.localProxyPort,
    localProxyAuth: s.localProxyAuth,
    testOnWifiOnly: s.testOnWifiOnly,
    latencyTtlHours: s.latencyTtlHours,
    autoUpdateHours: s.autoUpdateHours,
    updateOnWifiOnly: s.updateOnWifiOnly,
    showChangesBeforeUpdate: s.showChangesBeforeUpdate,
    dns: {
      fakeIp: s.dns.fakeIp,
      nameservers: s.dns.nameservers.slice(),
      fallback: s.dns.fallback.slice(),
      ipv6: s.dns.ipv6
    },
    tun: { stack: s.tun.stack, mtu: s.tun.mtu, ipv6: s.tun.ipv6, strictRoute: s.tun.strictRoute },
    accent: s.accent,
    appearance: s.appearance,
    shareDiagnostics: s.shareDiagnostics,
    webrtcLeakProtection: s.webrtcLeakProtection,
    kernel: s.kernel
  };
  return c;
}

export interface StorageInfo {
  nodesBytes: number;
  rulesBytes: number;
  freeBytes: number;
}

// ── 9. 命令 ──────────────────────────────────────────────────────────────
export enum CommandKind {
  SWITCH_NODE = 'switch_node',
  SWITCH_MODE = 'switch_mode',
  OPEN_NODE_QUERY = 'open_node_query',
  TEST_RULE = 'test_rule',
  OPEN_PAGE = 'open_page',
  TOGGLE_CONNECTION = 'toggle_connection'
}

export interface CommandSuggestion {
  kind: CommandKind;
  title: string;
  subtitle?: string;
  payload: string;
}

// ── 13. 连接轨迹 ─────────────────────────────────────────────────────────
export enum TraceTarget {
  UNCHANGED = 'unchanged',
  DIRECT = 'direct',
  SCENE = 'scene'
}

export interface TraceOverride {
  target: TraceTarget;
  sceneId?: string;
  persistent: boolean;
}

export interface ConnectionTrace {
  host: string;
  lastSeenAt: number;
  connections: number;
  totalBytes: number;
  rule: string;
  ruleSource?: string;
  scene?: string;
  sceneSource?: string;
  node?: NodeSummary;
  via?: string;
  exitIp?: string;
  exitRegion?: string;
  exitStableDays?: number;
  override?: TraceOverride;
}

// ── 15. 导入载荷 ─────────────────────────────────────────────────────────
export enum ImportPayloadKind {
  ZEPHYR = 'zephyr',
  CLASH_INSTALL = 'clashInstall',
  URL = 'url'
}

export interface ImportItem {
  name?: string;
  url: string;
  autoUpdateHours?: number;
}

export interface ImportPayload {
  kind: ImportPayloadKind;
  items: ImportItem[];
}
