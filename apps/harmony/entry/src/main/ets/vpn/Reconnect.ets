/*
 * 被杀重连（M3，契约 §16.a⑤ / §17.b⑤ 鸿蒙列）的纯逻辑与小文件 reconnect.json。三处共用：
 * - UI 进程（ConnectionCoordinator）：前台 / 轮询时发现隧道没了，按这里的决定原地重拉；
 * - 看门狗（ZephyrWatchdogAbility，workScheduler 唤醒，UI 进程已被回收时兜底）；
 * - VpnController：用户手动连接时清零，手动断开时清零（意图 active = false 本身就让两边停手）。
 *
 * 规则（对照 Android ReconnectBackoff 与参考实现 HarmonyOS-sing-box 1.1.4 的 F34-1/F34-2）：
 * - 只有“意图 active 且 onDemand 开”才自动重连；用户手动断开（含卡片、通知）→ 意图 active = false，不重连。
 * - 存活判断看 status.json：扩展运行中每 HEARTBEAT_MS 重写一次（at = 心跳），RUNNING 但心跳超过 STALE_MS
 *   视为进程已被杀（被杀时 onDestroy 不会跑，状态停在 running）。
 * - 冷却：第一次立即重拉，其后连续失败依次等 15 / 30 / 60 s（之后都是 60 s），从上一次尝试起算；
 *   另有预算：任意 RECONNECT_WINDOW_MS（10 分钟）内最多 RECONNECT_BUDGET 次，用完等窗口过去。
 * - 重拉后稳定运行 ≥ STABLE_MS 才把失败计数清零。
 * - 永久性失败（订阅不存在 / 无效、内核不支持 / 不可用、`geodata missing:`）不重试，等用户手动连接（同 Android）。
 * - 用户手动连接失败（不在重连序列里，failures = 0）也不自动重试：首页显示错误，由用户决定。
 * 纯逻辑：不 import 任何系统 Kit 之外的东西（文件读写复用 StartIntent 的原子写），workScheduler 扩展与 VPN 扩展都能引用。
 */
import { readFileText, StartIntent, VPN_DIR, VpnPhase, VpnStatus, writeFileAtomic } from './StartIntent';

const RECONNECT_FILE: string = 'reconnect.json';

/** 连续失败后的冷却（第 1、2、≥3 次失败之后）。 */
export const RECONNECT_COOLDOWN_MS: number[] = [15000, 30000, 60000];
export const RECONNECT_BUDGET: number = 5;
export const RECONNECT_WINDOW_MS: number = 600000;
/** 扩展运行中重写 status.json 的间隔（心跳）。 */
export const HEARTBEAT_MS: number = 10000;
/** 心跳超过这么久没更新 → 扩展进程已不在。 */
export const STALE_MS: number = 45000;
/** 启动中（STARTING / 意图刚写、扩展还没回报）给的宽限。 */
export const STARTING_GRACE_MS: number = 60000;
/** 重拉后连续运行这么久才算恢复（失败计数清零）。 */
export const STABLE_MS: number = 60000;

export interface ReconnectState {
  v: number;
  /** 本轮重连序列里已尝试、尚未稳定的次数；0 = 不在重连序列里。 */
  failures: number;
  /** 上一次重拉的时间（ms）；0 = 没有。 */
  lastAttemptAt: number;
  /** 预算窗口起点与窗口内已用次数。 */
  windowStart: number;
  windowCount: number;
  /** 最近一次重拉是谁发起的（'ui' / 'watchdog'），只进日志。 */
  by?: string;
}

export enum Liveness {
  /** 不需要隧道：没有意图 / 用户已断开 / 按需连接关闭。 */
  STOPPED = 'stopped',
  ALIVE = 'alive',
  STARTING = 'starting',
  /** 应该连着却不在了（被杀、被系统停掉、重连中的临时失败）。 */
  DEAD = 'dead',
  /** 失败且重试无用，或用户手动连接失败：等用户。 */
  GAVE_UP = 'gave_up'
}

export enum ReconnectAction {
  NONE = 'none',
  RESTART = 'restart',
  WAIT = 'wait',
  /** 不用再看护（停掉看门狗）。 */
  STOP = 'stop'
}

export interface ReconnectDecision {
  action: ReconnectAction;
  liveness: Liveness;
  /** action = WAIT 时还要等多久（ms）。 */
  waitMs: number;
  /** 写回的状态（稳定后清零等）；与输入相同则不必写。 */
  state: ReconnectState;
}

export function emptyReconnectState(): ReconnectState {
  const s: ReconnectState = { v: 1, failures: 0, lastAttemptAt: 0, windowStart: 0, windowCount: 0 };
  return s;
}

function num(v: number | undefined | null): boolean {
  return typeof v === 'number' && Number.isFinite(v) && v >= 0;
}

export class ReconnectPolicy {
  /** 按需连接开关：旧意图文件没有该字段时按设置默认值（开）。 */
  static onDemand(intent: StartIntent): boolean {
    return intent.onDemand !== false;
  }

  /** 失败码 / 内核消息是否“重试也没用”（同 Android ReconnectBackoff.onFailure 的 disarm 分支）。 */
  static isPermanent(code: string | undefined, message: string | undefined): boolean {
    if (code === 'subscription_not_found' || code === 'subscription_invalid' || code === 'kernel_unsupported' ||
      code === 'kernel_unavailable' || code === 'vpn_permission_denied') {
      return true;
    }
    const m = message === undefined ? '' : message.trim().toLowerCase();
    return m.startsWith('geodata missing:');
  }

  static liveness(intent: StartIntent | undefined, status: VpnStatus | undefined, state: ReconnectState, now: number): Liveness {
    if (intent === undefined || !intent.active || !ReconnectPolicy.onDemand(intent)) {
      return Liveness.STOPPED;
    }
    if (status === undefined || status.generation !== intent.generation) {
      // 意图刚写、扩展还没回报：宽限内算启动中。
      return now - intent.at <= STARTING_GRACE_MS ? Liveness.STARTING : Liveness.DEAD;
    }
    const age = now - status.at;
    switch (status.phase) {
      case VpnPhase.RUNNING:
        return age <= STALE_MS ? Liveness.ALIVE : Liveness.DEAD;
      case VpnPhase.STARTING:
        return age <= STARTING_GRACE_MS ? Liveness.STARTING : Liveness.DEAD;
      case VpnPhase.FAILED:
        if (ReconnectPolicy.isPermanent(status.errorCode, status.errorMessage) || state.failures === 0) {
          return Liveness.GAVE_UP;
        }
        return Liveness.DEAD;
      default:
        // IDLE / STOPPING 而意图仍 active：扩展被系统停掉（§17.b⑤ 照样重连）。
        return Liveness.DEAD;
    }
  }

  /** 冷却 + 预算：现在离允许下一次重拉还差多少 ms（0 = 可以）。 */
  static waitMs(state: ReconnectState, now: number): number {
    let wait = 0;
    if (state.failures > 0 && state.lastAttemptAt > 0) {
      const idx = Math.min(state.failures, RECONNECT_COOLDOWN_MS.length) - 1;
      wait = Math.max(0, state.lastAttemptAt + RECONNECT_COOLDOWN_MS[idx] - now);
    }
    if (state.windowStart > 0 && now - state.windowStart < RECONNECT_WINDOW_MS && state.windowCount >= RECONNECT_BUDGET) {
      wait = Math.max(wait, state.windowStart + RECONNECT_WINDOW_MS - now);
    }
    return wait;
  }

  /** 记一次重拉（调用方随后真的去 startVpnExtensionAbility）。 */
  static recordAttempt(state: ReconnectState, now: number, by: string): ReconnectState {
    const inWindow = state.windowStart > 0 && now - state.windowStart < RECONNECT_WINDOW_MS;
    const s: ReconnectState = {
      v: 1,
      failures: state.failures + 1,
      lastAttemptAt: now,
      windowStart: inWindow ? state.windowStart : now,
      windowCount: inWindow ? state.windowCount + 1 : 1,
      by: by
    };
    return s;
  }

  static decide(intent: StartIntent | undefined, status: VpnStatus | undefined, state: ReconnectState,
    now: number): ReconnectDecision {
    const live = ReconnectPolicy.liveness(intent, status, state, now);
    switch (live) {
      case Liveness.STOPPED:
      case Liveness.GAVE_UP: {
        const d: ReconnectDecision = { action: ReconnectAction.STOP, liveness: live, waitMs: 0, state: state };
        return d;
      }
      case Liveness.ALIVE: {
        // 重拉之后稳定运行够久：清零（预算窗口照旧，防止“起来一分钟就死”的循环）。
        let next: ReconnectState = state;
        if (state.failures > 0 && now - state.lastAttemptAt >= STABLE_MS) {
          const cleared: ReconnectState = {
            v: 1, failures: 0, lastAttemptAt: state.lastAttemptAt, windowStart: state.windowStart,
            windowCount: state.windowCount, by: state.by
          };
          next = cleared;
        }
        const d: ReconnectDecision = { action: ReconnectAction.NONE, liveness: live, waitMs: 0, state: next };
        return d;
      }
      case Liveness.STARTING: {
        const d: ReconnectDecision = { action: ReconnectAction.NONE, liveness: live, waitMs: 0, state: state };
        return d;
      }
      default: {
        const w = ReconnectPolicy.waitMs(state, now);
        const d: ReconnectDecision = {
          action: w > 0 ? ReconnectAction.WAIT : ReconnectAction.RESTART, liveness: live, waitMs: w, state: state
        };
        return d;
      }
    }
  }

  /**
   * 看门狗下一拍的延迟（workScheduler 的 earliestStartTime 是**相对**延迟毫秒数，F34-1）。
   * 健康 10 分钟；刚重拉 / 启动中 2 分钟确认结果；在冷却 / 预算里等到可以再试（至少 1 分钟）。
   */
  static watchdogDelay(d: ReconnectDecision): number {
    switch (d.action) {
      case ReconnectAction.RESTART:
        return 120000;
      case ReconnectAction.WAIT:
        return Math.max(60000, d.waitMs);
      default:
        return d.liveness === Liveness.STARTING ? 120000 : 600000;
    }
  }

  static encode(s: ReconnectState): string {
    return JSON.stringify(s);
  }

  /** 坏文件 / 缺字段 → 空状态（宁可多重拉一次，也不因为一次写坏就永远不重连；预算仍会限住）。 */
  static decode(text: string | undefined): ReconnectState {
    if (text === undefined || text.length === 0) {
      return emptyReconnectState();
    }
    let o: ReconnectState;
    try {
      o = JSON.parse(text) as ReconnectState;
    } catch (e) {
      return emptyReconnectState();
    }
    if (o === null || typeof o !== 'object' || o.v !== 1 || !num(o.failures) || !num(o.lastAttemptAt) ||
      !num(o.windowStart) || !num(o.windowCount)) {
      return emptyReconnectState();
    }
    const s: ReconnectState = {
      v: 1, failures: Math.floor(o.failures), lastAttemptAt: o.lastAttemptAt, windowStart: o.windowStart,
      windowCount: Math.floor(o.windowCount), by: typeof o.by === 'string' ? o.by : undefined
    };
    return s;
  }
}

/** filesDir/vpn/reconnect.json：UI 进程与看门狗都会写（原子写；偶发覆盖只影响一次计数）。 */
export class ReconnectStore {
  private dir: string;

  constructor(filesDir: string) {
    this.dir = filesDir + '/' + VPN_DIR;
  }

  read(): ReconnectState {
    return ReconnectPolicy.decode(readFileText(this.dir, RECONNECT_FILE));
  }

  write(s: ReconnectState): void {
    writeFileAtomic(this.dir, RECONNECT_FILE, ReconnectPolicy.encode(s));
  }

  /** 用户手动连接 / 断开：退出重连序列。写失败只影响冷却，不抛。 */
  reset(): void {
    try {
      this.write(emptyReconnectState());
    } catch (e) {
      // 下一次 decide 读到旧计数，最多多等一次冷却。
    }
  }
}
