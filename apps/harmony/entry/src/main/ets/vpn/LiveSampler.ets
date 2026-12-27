/*
 * VPN 扩展进程里的运行时采样（契约 §17.c：鸿蒙的流量 / 今日用量记账在扩展进程）。对照 Android CoreEngine.traffic()
 * 的采样循环 + UsageLedger + Mihomo.logs，以及 TunBridge 的 reloader：
 * - 1 Hz：zm_traffic → live.json；累计计数进 UsageLedger，≤ 每 5 s 连同最近 300 秒速率落 usage.json；
 *   zm_logs(since) 增量 → kernel-log.jsonl。
 * - 4 Hz：读 reload.json，新 seq 且 generation 是本实例 → reloader（重建运行配置 + zm_reload）→ reload-result.json。
 * - 扩展自己的行（启动失败原因、geodata、重载结果）也写进同一份日志（log()），日志页能看到启动为什么失败。
 * 文件格式见 LiveChannel.ets。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ErrorCode } from '../engine/Model';
import { ZephyrError } from '../engine/ZephyrEngine';
import {
  KernelLogWriter, LiveStore, LiveTraffic, RateSample, ReloadRequest, ReloadResult, TrafficHistory, UsageFile, UsageLedger,
  ZmLogs
} from './LiveChannel';
import { MihomoNative } from './MihomoNative';

const DOMAIN: number = 0x5A50;
const TAG: string = 'ZephyrVpnExt';

/** reloader 的结果：skipped = 配置没变没 reload；error = 失败（已按 §16.b① / core_crashed 分好码）。 */
export interface ReloadOutcome {
  skipped: boolean;
  error?: ZephyrError;
}

export type Reloader = (onlyIfChanged: boolean) => Promise<ReloadOutcome>;

export class LiveSampler {
  static readonly TICK_MS: number = 1000;
  static readonly RELOAD_POLL_MS: number = 250;
  static readonly SAVE_EVERY_MS: number = 5000;
  /** zm_logs 每次最多取的行数（环形缓冲 500）。 */
  static readonly LOG_BATCH: number = 200;

  private store: LiveStore;
  private writer: KernelLogWriter;
  private ledger: UsageLedger;
  private history: TrafficHistory = new TrafficHistory(300);
  private generation: number;
  private clock: () => number;
  private mihomo: MihomoNative | undefined = undefined;
  private since: number = 0;
  private savedAt: number = 0;
  private tickTimer: number = -1;
  private reloadTimer: number = -1;
  private handledSeq: number = 0;
  private reloading: boolean = false;
  private reloader: Reloader | undefined = undefined;

  constructor(filesDir: string, generation: number, clock?: () => number) {
    this.store = new LiveStore(filesDir);
    this.generation = generation;
    this.clock = clock ?? (() => Date.now());
    this.writer = new KernelLogWriter(filesDir, this.clock());
    const f = this.store.readUsage();
    this.ledger = new UsageLedger(f === undefined ? undefined : f.ledger);
    if (f !== undefined) {
      this.history.replace(f.recent);
    }
  }

  /** 扩展自己的日志行（不经 mihomo 环形缓冲）。失败只记 hilog。 */
  log(level: string, message: string): void {
    try {
      this.writer.append(this.clock(), level, message);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'kernel log write failed');
    }
  }

  /**
   * zm_start 之前调：记下环形缓冲当前最新序号（同 Android logSeq），之后的行（含启动失败原因）才是本次的。
   * 同一进程里上一轮留下的行不重复写。
   */
  prepare(mihomo: MihomoNative): void {
    this.mihomo = mihomo;
    if (!mihomo.available) {
      return;
    }
    try {
      this.since = ZmLogs.parse(mihomo.logs(Number.MAX_SAFE_INTEGER, 'error', 1)).seq;
    } catch (e) {
      this.since = 0;
    }
  }

  /** 把 zm_logs 里 since 之后的行写进日志文件（启动失败后也调一次，让失败原因可见）。 */
  drainLogs(): void {
    const m = this.mihomo;
    if (m === undefined || !m.available) {
      return;
    }
    try {
      const page = ZmLogs.parse(m.logs(this.since, 'debug', LiveSampler.LOG_BATCH));
      if (page.seq < this.since) {
        // 内核换了（序号回退）：从头拉。
        this.since = 0;
      }
      this.writer.appendAll(page.lines);
      this.since = Math.max(this.since, page.seq);
    } catch (e) {
      // 下一拍再试。
    }
  }

  /** 内核已起来：计数从零算（E39），开始 1 Hz 采样与重载轮询。 */
  start(reloader: Reloader | undefined): void {
    this.reloader = reloader;
    this.ledger.tunnelStarted();
    this.history.clear();
    // 本实例之前写下的请求一律作废（连接中要求的重载由 UI 连上后补发，§16.b③）。
    const pending = this.store.readReloadRequest();
    this.handledSeq = pending === undefined ? 0 : pending.seq;
    if (this.tickTimer < 0) {
      this.tickTimer = setInterval(() => this.tick(), LiveSampler.TICK_MS);
    }
    if (this.reloadTimer < 0 && reloader !== undefined) {
      this.reloadTimer = setInterval(() => this.pollReload(), LiveSampler.RELOAD_POLL_MS);
    }
    this.tick();
  }

  /** 幂等：停定时器、落盘账本、把 live.json 置零（UI 不会拿旧速率当现在）。 */
  stop(): void {
    if (this.tickTimer >= 0) {
      clearInterval(this.tickTimer);
      this.tickTimer = -1;
    }
    if (this.reloadTimer >= 0) {
      clearInterval(this.reloadTimer);
      this.reloadTimer = -1;
    }
    this.reloader = undefined;
    this.drainLogs();
    const now = this.clock();
    this.saveUsage(now);
    try {
      const t: LiveTraffic = { v: 1, generation: this.generation, at: now, upBps: 0, downBps: 0, upTotal: 0, downTotal: 0 };
      this.store.writeTraffic(t);
    } catch (e) {
      // 无害：UI 只在已连接时读。
    }
  }

  private tick(): void {
    const m = this.mihomo;
    if (m === undefined || !m.available) {
      return;
    }
    const now = this.clock();
    try {
      const t = m.traffic();
      this.ledger.record(t.upTotal + t.downTotal, now);
      const s: RateSample = { at: now, upBps: t.upBps, downBps: t.downBps };
      this.history.record(s);
      const live: LiveTraffic = {
        v: 1, generation: this.generation, at: now, upBps: t.upBps, downBps: t.downBps, upTotal: t.upTotal,
        downTotal: t.downTotal
      };
      this.store.writeTraffic(live);
    } catch (e) {
      // 写不下（磁盘满）也不影响隧道本身。
    }
    if (now - this.savedAt >= LiveSampler.SAVE_EVERY_MS) {
      this.saveUsage(now);
    }
    this.drainLogs();
  }

  private saveUsage(now: number): void {
    try {
      const f: UsageFile = { v: 1, ledger: this.ledger.state, recent: this.history.all(), savedAt: now };
      this.store.writeUsage(f);
      this.savedAt = now;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'usage save failed');
    }
  }

  private pollReload(): void {
    if (this.reloading || this.reloader === undefined) {
      return;
    }
    const req = this.store.readReloadRequest();
    if (req === undefined || req.seq <= this.handledSeq) {
      return;
    }
    this.handledSeq = req.seq;
    if (req.generation !== this.generation) {
      return;
    }
    this.reloading = true;
    this.handle(req).finally(() => {
      this.reloading = false;
    });
  }

  private async handle(req: ReloadRequest): Promise<void> {
    const r = this.reloader;
    let out: ReloadOutcome;
    try {
      out = r === undefined ? LiveSampler.failed('not running') : await r(req.onlyIfChanged);
    } catch (e) {
      const ze = ZephyrError.from(e as Object);
      const o: ReloadOutcome = { skipped: false, error: ze };
      out = o;
    }
    const err = out.error;
    const res: ReloadResult = {
      v: 1, generation: req.generation, seq: req.seq, at: this.clock(), ok: err === undefined, skipped: out.skipped,
      errorCode: err === undefined ? undefined : err.code, errorMessage: err === undefined ? undefined : err.message
    };
    if (err !== undefined) {
      this.log('error', 'reload failed: ' + err.code + ' ' + err.message);
    } else {
      this.log('info', out.skipped ? 'reload skipped: config unchanged' : 'config reloaded');
    }
    try {
      this.store.writeReloadResult(res);
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'reload result write failed');
    }
  }

  private static failed(msg: string): ReloadOutcome {
    const o: ReloadOutcome = { skipped: false, error: new ZephyrError(ErrorCode.NOT_RUNNING, msg) };
    return o;
  }
}
