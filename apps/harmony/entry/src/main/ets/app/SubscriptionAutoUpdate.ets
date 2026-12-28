/*
 * 订阅后台自动更新的调度（契约 §16.c autoUpdateHours / updateOnWifiOnly、§16.f「订阅自动更新」行、§29.c；对照 Android
 * SubscriptionWorker 每小时 updateDue、iOS BGAppRefresh + 回前台检查）。
 *
 * 鸿蒙做法（不用常驻通知 / 提醒代理）：UI 进程活着时
 *   - 启动后检查一次，之后每小时一次（setInterval，进程被系统冻结时自然停，解冻后续上）；
 *   - 回前台（EntryAbility.onForeground）检查一次；
 *   - 隧道从已连接变为断开时检查一次（§17.d：连接中没有回环 mixed 端口时拉取会推迟到断开后）。
 * 真正的“该不该更新”在核心（dueSubscriptions 按各订阅的间隔，0 = 手动），重载与否在 NativeEngine.updateDue（§29.c）。
 * 这里只管节流（两次检查至少隔 MIN_GAP_MS）、单飞（上一轮没完不再起）和“仅 Wi‑Fi”约束。
 *
 * 不用 WorkScheduler：它在独立进程里，要再打开一份核心目录，与 UI / VPN 扩展进程里的核心实例并发写，UI 那份内存状态会过期；
 * 且隧道运行中没有回环端口时本来也要推迟。见 docs/M1-native-engine.md「订阅自动更新」。
 */
import { connection } from '@kit.NetworkKit';
import { ConnectionState, ConnectionStatus, Settings } from '../engine/Model';
import { StateStream, Subscription as StreamSub } from '../engine/Stream';

/** NativeEngine.updateDue 的最小面（测试用替身）。 */
export interface AutoUpdateTarget {
  updateDue: () => Promise<string[]>;
}

export interface AutoUpdateEnv {
  now: () => number;
  /** 当前默认网络是 Wi‑Fi（取不到按 false）。 */
  onWifi: () => boolean;
  settings: () => Settings;
}

export enum AutoUpdateSkip {
  BUSY = 'busy',
  THROTTLED = 'throttled',
  WIFI_ONLY = 'wifi_only'
}

export class SubscriptionAutoUpdate {
  static readonly CHECK_MS: number = 3600000;
  static readonly MIN_GAP_MS: number = 15 * 60000;

  private target: AutoUpdateTarget;
  private env: AutoUpdateEnv;
  private running: boolean = false;
  private lastRun: number = -1;
  private timer: number = -1;
  private connSub: StreamSub | undefined = undefined;
  private wasConnected: boolean = false;
  /** 最近一次检查的结果（测试 / 诊断）：更新了的 id，或跳过原因。 */
  lastOutcome: string[] | AutoUpdateSkip | undefined = undefined;

  constructor(target: AutoUpdateTarget, env: AutoUpdateEnv) {
    this.target = target;
    this.env = env;
  }

  /** 开始：立即检查一次，之后每小时；connection 给出时断开后补一次检查。 */
  start(conn?: StateStream<ConnectionState>): void {
    this.stop();
    this.trigger();
    this.timer = setInterval(() => {
      this.trigger();
    }, SubscriptionAutoUpdate.CHECK_MS);
    if (conn !== undefined) {
      this.wasConnected = conn.value.status === ConnectionStatus.CONNECTED;
      this.connSub = conn.subscribe((c: ConnectionState) => {
        const now = c.status === ConnectionStatus.CONNECTED;
        if (this.wasConnected && c.status === ConnectionStatus.DISCONNECTED) {
          this.trigger(true);
        }
        this.wasConnected = now;
      });
    }
  }

  stop(): void {
    if (this.timer >= 0) {
      clearInterval(this.timer);
      this.timer = -1;
    }
    if (this.connSub !== undefined) {
      this.connSub.cancel();
      this.connSub = undefined;
    }
  }

  /** 检查一次；force 跳过节流（断开后）。返回更新了的 id，跳过时返回原因。 */
  async trigger(force?: boolean): Promise<string[] | AutoUpdateSkip> {
    const out = await this.run(force === true);
    this.lastOutcome = out;
    return out;
  }

  private async run(force: boolean): Promise<string[] | AutoUpdateSkip> {
    if (this.running) {
      return AutoUpdateSkip.BUSY;
    }
    const now = this.env.now();
    if (!force && this.lastRun >= 0 && now - this.lastRun < SubscriptionAutoUpdate.MIN_GAP_MS) {
      return AutoUpdateSkip.THROTTLED;
    }
    if (this.env.settings().updateOnWifiOnly && !this.env.onWifi()) {
      return AutoUpdateSkip.WIFI_ONLY;
    }
    this.running = true;
    this.lastRun = now;
    try {
      return await this.target.updateDue();
    } catch (e) {
      return [];
    } finally {
      this.running = false;
    }
  }

  /** 真机：默认网络的承载类型里有 Wi‑Fi。 */
  static deviceOnWifi(): boolean {
    try {
      const h = connection.getDefaultNetSync();
      if (h === undefined || h === null || h.netId === 0) {
        return false;
      }
      const caps = connection.getNetCapabilitiesSync(h);
      return caps.bearerTypes.indexOf(connection.NetBearType.BEARER_WIFI) >= 0;
    } catch (e) {
      return false;
    }
  }
}
