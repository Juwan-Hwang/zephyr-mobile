/*
 * 运行中内核的数据在 VPN 扩展进程（libzmihomo.so 只在那里加载），UI 进程经 filesDir/vpn/ 下几份小文件读（同 StartIntent）：
 *
 * | 文件 | 写方 | 读方 | 内容 |
 * |---|---|---|---|
 * | live.json | 扩展，1 Hz | UI | 最新一次 zm_traffic（速率 + 累计） |
 * | usage.json | 扩展，≤ 每 5 s + 停止时 | UI | 今日用量账本（§14.w UsageLedger，24 小时桶 + 在线时长）+ 最近 300 秒速率（#208 回填曲线） |
 * | kernel-log.jsonl | 扩展，有新行时追加 | UI 尾读 | zm_logs 增量 + 扩展自己的行（启动失败原因等）；> 256 KB 时只留最后 500 行 |
 * | reload.json | UI | 扩展，4 Hz | 热重载请求（§16.b③），seq 递增 |
 * | reload-result.json | 扩展 | UI | 对应 seq 的结果 |
 *
 * 为什么不用控制口：MihomoClient（core-ohos，unix socket REST）没有流量 / 日志接口；契约 §17.c 也定了鸿蒙“流量 / 今日用量
 * 记账在扩展进程，UI 回前台时读”。策略组 / 连接 / 最近主机 / 轨迹 / 测组仍走 MihomoClient（ctl.sock）。
 * 单写者：每份文件只有一个进程写；整份替换的一律“临时文件 + rename”（readFileText 要么旧要么新）。
 */
import { fileIo } from '@kit.CoreFileKit';
import { readFileText, VPN_DIR, writeFileAtomic } from './StartIntent';

export const LIVE_FILE: string = 'live.json';
export const USAGE_FILE: string = 'usage.json';
export const KERNEL_LOG_FILE: string = 'kernel-log.jsonl';
export const RELOAD_REQUEST_FILE: string = 'reload.json';
export const RELOAD_RESULT_FILE: string = 'reload-result.json';

/** 速率样本（与 Model.TrafficSample 同形，这里不依赖 engine/）。 */
export interface RateSample {
  at: number;
  upBps: number;
  downBps: number;
}

// ── 流量快照 ─────────────────────────────────────────────────────────────

export interface LiveTraffic {
  v: number;
  /** 写入时扩展所跑的启动意图 generation。 */
  generation: number;
  at: number;
  upBps: number;
  downBps: number;
  upTotal: number;
  downTotal: number;
}

function num(v: number | undefined | null): boolean {
  return typeof v === 'number' && Number.isFinite(v);
}

export class LiveTrafficCodec {
  static decode(text: string | undefined): LiveTraffic | undefined {
    if (text === undefined) {
      return undefined;
    }
    let o: LiveTraffic;
    try {
      o = JSON.parse(text) as LiveTraffic;
    } catch (e) {
      return undefined;
    }
    if (o === null || typeof o !== 'object' || o.v !== 1 || !num(o.generation) || !num(o.at) || !num(o.upBps) ||
      !num(o.downBps) || !num(o.upTotal) || !num(o.downTotal)) {
      return undefined;
    }
    const t: LiveTraffic = {
      v: 1, generation: o.generation, at: o.at, upBps: o.upBps, downBps: o.downBps, upTotal: o.upTotal, downTotal: o.downTotal
    };
    return t;
  }
}

// ── 最近速率（对照 Android TrafficHistory）───────────────────────────────

/** 最近 capacity 个速率样本（最新在后）。同一秒的新样本替换旧的；时钟回拨清空。 */
export class TrafficHistory {
  private ring: RateSample[] = [];
  private capacity: number;

  constructor(capacity?: number) {
    this.capacity = capacity ?? 300;
  }

  record(s: RateSample): void {
    const n = this.ring.length;
    const last = n > 0 ? this.ring[n - 1] : undefined;
    if (last !== undefined && Math.floor(s.at / 1000) === Math.floor(last.at / 1000)) {
      this.ring[n - 1] = s;
      return;
    }
    if (last !== undefined && s.at < last.at) {
      this.ring = [];
    }
    if (this.ring.length >= this.capacity) {
      this.ring.shift();
    }
    this.ring.push(s);
  }

  /** now 之前 seconds 秒内的样本，旧的在前，最多 seconds 个。 */
  recent(seconds: number, now: number): RateSample[] {
    if (seconds <= 0) {
      return [];
    }
    const from = now - seconds * 1000;
    const out = this.ring.filter((s: RateSample) => s.at > from && s.at <= now);
    return out.length > seconds ? out.slice(out.length - seconds) : out;
  }

  all(): RateSample[] {
    return this.ring.slice();
  }

  replace(samples: RateSample[]): void {
    this.ring = [];
    for (const s of samples) {
      this.record(s);
    }
  }

  clear(): void {
    this.ring = [];
  }
}

// ── 今日用量账本（对照 Android / iOS UsageLedger，§14.w）────────────────────

export interface UsageState {
  /** 本地日期 YYYY-MM-DD；空串 = 还没记过。 */
  day: string;
  hourly: number[];
  onlineMs: number;
  /** 上一次读到的 up+down 累计；-1 = 内核刚（重）启，下一次读数全算新流量（E39）。 */
  lastTotal: number;
  lastAt: number;
}

export interface DayHour {
  day: string;
  hour: number;
}

function pad2(n: number): string {
  return n < 10 ? '0' + n : String(n);
}

/** 默认按设备本地时区。 */
export function localDayHour(now: number): DayHour {
  const d = new Date(now);
  const r: DayHour = { day: d.getFullYear() + '-' + pad2(d.getMonth() + 1) + '-' + pad2(d.getDate()), hour: d.getHours() };
  return r;
}

export function emptyUsage(day: string): UsageState {
  const h: number[] = [];
  for (let i = 0; i < 24; i++) {
    h.push(0);
  }
  const s: UsageState = { day: day, hourly: h, onlineMs: 0, lastTotal: -1, lastAt: 0 };
  return s;
}

export class UsageLedger {
  /** 两次读数间隔超过这个就不算在线（隧道断过 / 进程被冻结）。 */
  static readonly ONLINE_GAP_MAX_MS: number = 10000;
  state: UsageState;
  private clockOf: (now: number) => DayHour;

  constructor(state?: UsageState, clockOf?: (now: number) => DayHour) {
    this.state = state ?? emptyUsage('');
    this.clockOf = clockOf ?? localDayHour;
  }

  /** total = mihomo 的 up+down 累计字节。计数器变小 = 内核重启，新读数全算新流量；跨天从零开始。 */
  record(total: number, now: number): void {
    const t = this.clockOf(now);
    let s = this.state;
    if (s.day !== t.day) {
      const fresh = emptyUsage(t.day);
      fresh.lastTotal = s.lastTotal;
      fresh.lastAt = s.lastAt;
      s = fresh;
    }
    const delta = s.lastTotal < 0 || total < s.lastTotal ? Math.max(0, total) : total - s.lastTotal;
    const gap = now - s.lastAt;
    const online = s.lastAt > 0 && gap >= 1 && gap <= UsageLedger.ONLINE_GAP_MAX_MS ? gap : 0;
    const hourly = s.hourly.slice();
    if (t.hour >= 0 && t.hour < 24) {
      hourly[t.hour] = hourly[t.hour] + delta;
    }
    const next: UsageState = { day: s.day, hourly: hourly, onlineMs: s.onlineMs + online, lastTotal: total, lastAt: now };
    this.state = next;
  }

  /** 内核（重）启：忘掉上个进程的计数与采样时间（iOS tunnelStarted）。 */
  tunnelStarted(): void {
    const s = this.state;
    const next: UsageState = { day: s.day, hourly: s.hourly.slice(), onlineMs: s.onlineMs, lastTotal: -1, lastAt: 0 };
    this.state = next;
  }

  /** 今天的账；账本停在前一天 → 今天为零。 */
  today(now: number): UsageState {
    const day = this.clockOf(now).day;
    return this.state.day === day ? this.state : emptyUsage(day);
  }

  static total(s: UsageState): number {
    let n = 0;
    for (const h of s.hourly) {
      n += h;
    }
    return n;
  }
}

/** usage.json 的整份内容。 */
export interface UsageFile {
  v: number;
  ledger: UsageState;
  /** 最近速率（旧的在前，≤ 300）。 */
  recent: RateSample[];
  savedAt: number;
}

export class UsageCodec {
  static decodeState(o: UsageState | undefined | null): UsageState | undefined {
    if (o === undefined || o === null || typeof o !== 'object' || typeof o.day !== 'string' || !Array.isArray(o.hourly) ||
      o.hourly.length !== 24 || !num(o.onlineMs) || !num(o.lastTotal) || !num(o.lastAt)) {
      return undefined;
    }
    const h: number[] = [];
    for (const x of o.hourly) {
      h.push(num(x) ? x : 0);
    }
    const s: UsageState = { day: o.day, hourly: h, onlineMs: o.onlineMs, lastTotal: o.lastTotal, lastAt: o.lastAt };
    return s;
  }

  static decode(text: string | undefined): UsageFile | undefined {
    if (text === undefined) {
      return undefined;
    }
    let o: UsageFile;
    try {
      o = JSON.parse(text) as UsageFile;
    } catch (e) {
      return undefined;
    }
    if (o === null || typeof o !== 'object' || o.v !== 1) {
      return undefined;
    }
    const st = UsageCodec.decodeState(o.ledger);
    if (st === undefined) {
      return undefined;
    }
    const recent: RateSample[] = [];
    if (Array.isArray(o.recent)) {
      for (const r of o.recent) {
        if (r !== null && typeof r === 'object' && num(r.at) && num(r.upBps) && num(r.downBps)) {
          const x: RateSample = { at: r.at, upBps: r.upBps, downBps: r.downBps };
          recent.push(x);
        }
      }
    }
    const f: UsageFile = { v: 1, ledger: st, recent: recent, savedAt: num(o.savedAt) ? o.savedAt : 0 };
    return f;
  }
}

// ── 内核日志（扩展追加、UI 尾读）──────────────────────────────────────────

/** 一行：b = 写方启动时刻（扩展实例），n = 写方行号（单调），t / l / m = 时间 / 级别 / 正文。 */
export interface KernelLogLine {
  b: number;
  n: number;
  t: number;
  l: string;
  m: string;
}

/** zm_logs 的返回（mihomo-mobile/logs.go）。 */
export interface ZmLogLine {
  seq: number;
  level: string;
  msg: string;
  at: number;
}

export interface ZmLogPage {
  seq: number;
  lines: ZmLogLine[];
}

export class ZmLogs {
  /** 解析失败 → seq 0、无行（同 Android LogsJson）。 */
  static parse(raw: string): ZmLogPage {
    const empty: ZmLogPage = { seq: 0, lines: [] };
    let o: ZmLogPage;
    try {
      o = JSON.parse(raw) as ZmLogPage;
    } catch (e) {
      return empty;
    }
    if (o === null || typeof o !== 'object') {
      return empty;
    }
    const lines: ZmLogLine[] = [];
    if (Array.isArray(o.lines)) {
      for (const l of o.lines) {
        if (l !== null && typeof l === 'object') {
          const x: ZmLogLine = {
            seq: num(l.seq) ? l.seq : 0,
            level: typeof l.level === 'string' ? l.level : 'info',
            msg: typeof l.msg === 'string' ? l.msg : '',
            at: num(l.at) ? l.at : 0
          };
          lines.push(x);
        }
      }
    }
    const p: ZmLogPage = { seq: num(o.seq) ? o.seq : 0, lines: lines };
    return p;
  }
}

/** UTF-8 字节数（尾读按字节偏移前进）。 */
export function utf8Bytes(s: string): number {
  let n = 0;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    if (c < 0x80) {
      n += 1;
    } else if (c < 0x800) {
      n += 2;
    } else if (c >= 0xD800 && c <= 0xDBFF && i + 1 < s.length) {
      n += 4;
      i++;
    } else {
      n += 3;
    }
  }
  return n;
}

/** (b, n) 严格比 (b0, n0) 新。 */
export function newerLine(b: number, n: number, b0: number, n0: number): boolean {
  return b > b0 || (b === b0 && n > n0);
}

export class KernelLogCodec {
  static encode(l: KernelLogLine): string {
    return JSON.stringify(l);
  }

  static decode(line: string): KernelLogLine | undefined {
    if (line.length === 0) {
      return undefined;
    }
    let o: KernelLogLine;
    try {
      o = JSON.parse(line) as KernelLogLine;
    } catch (e) {
      return undefined;
    }
    if (o === null || typeof o !== 'object' || !num(o.b) || !num(o.n) || !num(o.t) || typeof o.l !== 'string' ||
      typeof o.m !== 'string') {
      return undefined;
    }
    const r: KernelLogLine = { b: o.b, n: o.n, t: o.t, l: o.l, m: o.m };
    return r;
  }

  /** 一段文本里完整的行（最后一个 \n 之前）；不完整的尾巴留给下次。 */
  static complete(text: string): string[] {
    const end = text.lastIndexOf('\n');
    if (end < 0) {
      return [];
    }
    return text.substring(0, end).split('\n');
  }
}

/** 扩展进程：追加写。超过 MAX_BYTES 时原子改写为最后 KEEP 行（且 ≤ MAX_BYTES / 2）。 */
export class KernelLogWriter {
  static readonly MAX_BYTES: number = 256 * 1024;
  static readonly KEEP: number = 500;
  readonly boot: number;
  private n: number = 0;
  private dir: string;
  private path: string;
  private bytes: number = -1;

  constructor(filesDir: string, boot: number) {
    this.dir = filesDir + '/' + VPN_DIR;
    this.path = this.dir + '/' + KERNEL_LOG_FILE;
    this.boot = boot;
  }

  append(at: number, level: string, message: string): void {
    const l: KernelLogLine = { b: this.boot, n: ++this.n, t: at, l: level, m: message };
    this.write(KernelLogCodec.encode(l) + '\n');
  }

  /** 一批一次 write（读方要么看到整行要么看不到）。 */
  appendAll(lines: ZmLogLine[]): void {
    if (lines.length === 0) {
      return;
    }
    let text = '';
    for (const z of lines) {
      const l: KernelLogLine = { b: this.boot, n: ++this.n, t: z.at > 0 ? z.at : Date.now(), l: z.level, m: z.msg };
      text += KernelLogCodec.encode(l) + '\n';
    }
    this.write(text);
  }

  private write(text: string): void {
    if (!fileIo.accessSync(this.dir)) {
      fileIo.mkdirSync(this.dir, true);
    }
    if (this.bytes < 0) {
      this.bytes = fileIo.accessSync(this.path) ? fileIo.statSync(this.path).size : 0;
    }
    const f = fileIo.openSync(this.path, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.APPEND);
    try {
      fileIo.writeSync(f.fd, text);
    } finally {
      fileIo.closeSync(f);
    }
    this.bytes += utf8Bytes(text);
    if (this.bytes > KernelLogWriter.MAX_BYTES) {
      this.rotate();
    }
  }

  private rotate(): void {
    const text = readFileText(this.dir, KERNEL_LOG_FILE);
    if (text === undefined) {
      this.bytes = 0;
      return;
    }
    const lines = KernelLogCodec.complete(text);
    // 最后 KEEP 行，且不超过 MAX_BYTES 的一半（长行时不至于每次追加都改写）。
    const keep: string[] = [];
    let bytes = 0;
    for (let i = lines.length - 1; i >= 0 && keep.length < KernelLogWriter.KEEP; i--) {
      const b = utf8Bytes(lines[i]) + 1;
      if (bytes + b > KernelLogWriter.MAX_BYTES / 2 && keep.length > 0) {
        break;
      }
      keep.push(lines[i]);
      bytes += b;
    }
    keep.reverse();
    const body = keep.length > 0 ? keep.join('\n') + '\n' : '';
    writeFileAtomic(this.dir, KERNEL_LOG_FILE, body);
    this.bytes = utf8Bytes(body);
  }
}

/**
 * UI 进程：按字节偏移尾读。文件被改写（inode 变 / 变短）→ 从头读，只要比上次读到的 (b, n) 新的行。
 * 首次 poll 只回放最后 replay 行（日志页晚打开也看得到启动失败的原因）。
 */
export class KernelLogTail {
  private path: string;
  private offset: number = 0;
  private ino: string = '';
  private lastB: number = -1;
  private lastN: number = -1;
  private replay: number;
  private first: boolean = true;

  constructor(filesDir: string, replay?: number) {
    this.path = filesDir + '/' + VPN_DIR + '/' + KERNEL_LOG_FILE;
    this.replay = replay ?? 200;
  }

  poll(): KernelLogLine[] {
    let size = 0;
    let ino = '';
    try {
      if (!fileIo.accessSync(this.path)) {
        return [];
      }
      const st = fileIo.statSync(this.path);
      size = st.size;
      ino = String(st.ino);
    } catch (e) {
      return [];
    }
    if (ino !== this.ino || size < this.offset) {
      this.ino = ino;
      this.offset = 0;
    }
    if (size <= this.offset) {
      return [];
    }
    let text = '';
    try {
      text = fileIo.readTextSync(this.path, { offset: this.offset, length: size - this.offset });
    } catch (e) {
      return [];
    }
    const lines = KernelLogCodec.complete(text);
    if (lines.length === 0) {
      return [];
    }
    let consumed = 0;
    for (const l of lines) {
      consumed += utf8Bytes(l) + 1;
    }
    this.offset += consumed;
    const out: KernelLogLine[] = [];
    for (const raw of lines) {
      const l = KernelLogCodec.decode(raw);
      if (l !== undefined && newerLine(l.b, l.n, this.lastB, this.lastN)) {
        out.push(l);
        this.lastB = l.b;
        this.lastN = l.n;
      }
    }
    if (this.first) {
      this.first = false;
      return out.length > this.replay ? out.slice(out.length - this.replay) : out;
    }
    return out;
  }
}

// ── 热重载请求 / 结果（§16.b③）─────────────────────────────────────────────

export interface ReloadRequest {
  v: number;
  /** 只给这个 generation 的扩展实例（断开 / 重连后旧请求作废）。 */
  generation: number;
  seq: number;
  at: number;
  /** true（订阅更新，§16.f E33）：重建出的配置与内核正在跑的相同 → 不 zm_reload。 */
  onlyIfChanged: boolean;
}

export interface ReloadResult {
  v: number;
  generation: number;
  seq: number;
  at: number;
  ok: boolean;
  /** ok 且配置没变、没有 zm_reload。 */
  skipped: boolean;
  /** ErrorCode 序列化名（ok = false 时）：生成配置失败按 §16.b①（多为 storage_full / internal），zm_reload 失败 core_crashed。 */
  errorCode?: string;
  /** 只进日志。 */
  errorMessage?: string;
}

export class ReloadCodec {
  static decodeRequest(text: string | undefined): ReloadRequest | undefined {
    if (text === undefined) {
      return undefined;
    }
    let o: ReloadRequest;
    try {
      o = JSON.parse(text) as ReloadRequest;
    } catch (e) {
      return undefined;
    }
    if (o === null || typeof o !== 'object' || o.v !== 1 || !num(o.generation) || !num(o.seq) || !num(o.at) ||
      typeof o.onlyIfChanged !== 'boolean') {
      return undefined;
    }
    const r: ReloadRequest = { v: 1, generation: o.generation, seq: o.seq, at: o.at, onlyIfChanged: o.onlyIfChanged };
    return r;
  }

  static decodeResult(text: string | undefined): ReloadResult | undefined {
    if (text === undefined) {
      return undefined;
    }
    let o: ReloadResult;
    try {
      o = JSON.parse(text) as ReloadResult;
    } catch (e) {
      return undefined;
    }
    if (o === null || typeof o !== 'object' || o.v !== 1 || !num(o.generation) || !num(o.seq) || !num(o.at) ||
      typeof o.ok !== 'boolean') {
      return undefined;
    }
    const r: ReloadResult = {
      v: 1, generation: o.generation, seq: o.seq, at: o.at, ok: o.ok, skipped: o.skipped === true,
      errorCode: typeof o.errorCode === 'string' ? o.errorCode : undefined,
      errorMessage: typeof o.errorMessage === 'string' ? o.errorMessage : undefined
    };
    return r;
  }
}

/** 配置变化判定（不是密码学用途）：两路 32 位 FNV-1a + 长度。配置正文含节点凭据，只留指纹。 */
export function configFingerprint(s: string): string {
  let a = 0x811c9dc5;
  let b = 0x01000193 ^ s.length;
  for (let i = 0; i < s.length; i++) {
    const c = s.charCodeAt(i);
    a = Math.imul(a ^ c, 0x01000193) >>> 0;
    b = Math.imul(b ^ (c + i), 0x5bd1e995) >>> 0;
  }
  return s.length.toString(36) + '.' + a.toString(36) + '.' + b.toString(36);
}

// ── 两端共用的读写入口 ───────────────────────────────────────────────────

export class LiveStore {
  private dir: string;

  constructor(filesDir: string) {
    this.dir = filesDir + '/' + VPN_DIR;
  }

  readTraffic(): LiveTraffic | undefined {
    return LiveTrafficCodec.decode(readFileText(this.dir, LIVE_FILE));
  }

  /** 扩展：每秒一次，不 fsync 的快照也可以，但沿用原子写，读方不会读到半份。 */
  writeTraffic(t: LiveTraffic): void {
    writeFileAtomic(this.dir, LIVE_FILE, JSON.stringify(t));
  }

  readUsage(): UsageFile | undefined {
    return UsageCodec.decode(readFileText(this.dir, USAGE_FILE));
  }

  writeUsage(f: UsageFile): void {
    writeFileAtomic(this.dir, USAGE_FILE, JSON.stringify(f));
  }

  readReloadRequest(): ReloadRequest | undefined {
    return ReloadCodec.decodeRequest(readFileText(this.dir, RELOAD_REQUEST_FILE));
  }

  writeReloadRequest(r: ReloadRequest): void {
    writeFileAtomic(this.dir, RELOAD_REQUEST_FILE, JSON.stringify(r));
  }

  readReloadResult(): ReloadResult | undefined {
    return ReloadCodec.decodeResult(readFileText(this.dir, RELOAD_RESULT_FILE));
  }

  writeReloadResult(r: ReloadResult): void {
    writeFileAtomic(this.dir, RELOAD_RESULT_FILE, JSON.stringify(r));
  }
}
