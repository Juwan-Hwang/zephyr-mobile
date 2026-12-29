/*
 * 首页开关背后的连接编排（对照 Android ConnectionController）：契约 §11 平台层先起 VPN 扩展，再 engine.connect。
 * - connect：读当前模式与设置 → vpn.start → 等扩展回报 RUNNING → engine.connect；扩展 FAILED / 超时 →
 *   engine.reportConnectFailure，让首页按错误码显示原因。engine.connect 自己失败（如没有订阅）→ 停掉扩展并回报。
 * - disconnect：engine.disconnect → vpn.stop。
 * - 运行中扩展自己变 IDLE（系统设置里关掉 VPN、被别的 VPN 顶掉）→ engine.disconnect，开关跟着回到“未连接”。
 * - §23.c：每次 engine.connect 前取生效订阅（列表第一个）的 runtimeConfigNotes，非空时打一行 info
 *   `runtime config keeps subscription keys: …`（hilog，不进 UI）；取不到就跳过。
 * - 被杀重连（M3，§16.a⑤ / §17.b⑤）：运行中扩展没了（心跳过期 / 被系统停掉）而意图仍 active、按需连接开着 →
 *   引擎先回到“未连接”，再按 Reconnect.ets 的冷却原地重拉（VpnController.resume）；回前台时也查一次（checkReconnect）。
 *   UI 进程被回收期间由看门狗（watchdog/ZephyrWatchdogAbility）重拉。扩展在跑而引擎未连接（冷启动、看门狗拉起后回前台）→
 *   直接接管（engine.connect），不再起一次扩展。重试无用 / 用户手动连接失败 → 不重拉，首页照常显示错误。
 * vpn 为 undefined（DevEco 预览器没有 UIAbility）时只驱动引擎，界面照常可点。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Diagnostics } from '../engine/Diagnostics';
import { ConnectionStatus, ErrorCode, Settings, ZephyrErrorInfo } from '../engine/Model';
import { EventStream, Subscription as StreamSub } from '../engine/Stream';
import { ZephyrEngine, ZephyrError } from '../engine/ZephyrEngine';
import { VpnPhase } from '../vpn/StartIntent';
import { VpnController, VpnState } from '../vpn/VpnController';
import { Liveness, ReconnectAction } from '../vpn/Reconnect';
import { PerAppLists } from './PerAppProxy';

function errorFromInfo(info: ZephyrErrorInfo | undefined): ZephyrError {
  if (info === undefined) {
    return new ZephyrError(ErrorCode.INTERNAL, 'vpn failed');
  }
  return new ZephyrError(info.code, info.message);
}

export class ConnectionCoordinator {
  private engine: ZephyrEngine;
  private vpn: VpnController | undefined;
  private vpnSub: StreamSub | undefined = undefined;
  /** 等扩展回报的那次启动的 generation；0 = 没在等。 */
  private pendingGeneration: number = 0;
  private wasRunning: boolean = false;
  private busy: boolean = false;
  private settingsSub: StreamSub | undefined = undefined;
  private lastOnDemand: boolean | undefined = undefined;
  private reconnectTimer: number = -1;
  /** M3 分应用代理：连接时取当前生效名单（AppServices 接上 SettingsStore.perApp）；未接 = 不分应用。 */
  perAppLists: (() => PerAppLists) | undefined = undefined;
  /** 本会话里由 UI 发起过重拉、还没看到结果：重试无用时才把失败交给首页（冷启动读到的旧失败不弹）。 */
  private resuming: boolean = false;

  constructor(engine: ZephyrEngine, vpn: VpnController | undefined) {
    this.engine = engine;
    this.vpn = vpn;
    if (vpn !== undefined) {
      this.vpnSub = vpn.state().subscribe((s: VpnState) => this.onVpnState(s));
      this.settingsSub = engine.settings().subscribe((s: Settings) => {
        // 首次回放也同步（CodeAnt #400）：升级前写的意图没有 onDemand（按开处理），设置里是关时冷启动就要改过来。
        // setOnDemand 在值相同 / 没在连时什么都不做。
        if (this.lastOnDemand === undefined || this.lastOnDemand !== s.onDemand) {
          vpn.setOnDemand(s.onDemand);
          if (!s.onDemand) {
            this.cancelReconnect();
          }
        }
        this.lastOnDemand = s.onDemand;
      });
    }
  }

  get hasVpn(): boolean {
    return this.vpn !== undefined;
  }

  /** 首页开关：连接中 / 断开中忽略重复点击。 */
  async toggle(): Promise<void> {
    const st = this.engine.connectionState().value.status;
    if (st === ConnectionStatus.CONNECTED) {
      await this.disconnect();
    } else if (st === ConnectionStatus.DISCONNECTED || st === ConnectionStatus.FAILED) {
      await this.connect();
    }
  }

  /** §16.b②：没有订阅时连接改为打开导入（订阅页展开“添加订阅”），不起 VPN、不弹授权。值无意义，只是事件。 */
  readonly importRequests: EventStream<number> = new EventStream<number>();

  /** 同 Android ConnectionController.hasNoSubscription：取不到时按“有”处理（照常连接）。 */
  async hasNoSubscription(): Promise<boolean> {
    try {
      return (await this.engine.subscriptionsSummary()).count === 0;
    } catch (e) {
      return false;
    }
  }

  async connect(): Promise<void> {
    if (this.busy) {
      return;
    }
    if (await this.hasNoSubscription()) {
      this.importRequests.emit(1);
      return;
    }
    this.busy = true;
    this.cancelReconnect();
    this.resuming = false;
    try {
      const vpn = this.vpn;
      if (vpn === undefined) {
        await this.logRuntimeNotes();
        await this.engine.connect();
        return;
      }
      const mode = this.engine.connectionState().value.mode;
      const settings = this.engine.settings().value;
      await this.ensureCredential();
      const apps = this.perAppLists !== undefined ? this.perAppLists() : undefined;
      await vpn.start({
        mode: mode, settings: settings, auto: false, allowSimulated: this.engine.kind === 'mock',
        excludedApps: apps === undefined ? [] : apps.excluded, allowedApps: apps === undefined ? [] : apps.allowed
      });
      const gen = vpn.state().value.generation;
      if (vpn.state().value.phase === VpnPhase.RUNNING) {
        await this.engineConnect();
      } else {
        this.pendingGeneration = gen;
      }
    } catch (e) {
      this.engine.reportConnectFailure(ZephyrError.from(e as Object));
    } finally {
      this.busy = false;
    }
  }

  async disconnect(): Promise<void> {
    this.pendingGeneration = 0;
    this.resuming = false;
    this.cancelReconnect();
    try {
      await this.engine.disconnect();
    } finally {
      if (this.vpn !== undefined) {
        await this.vpn.stop();
      }
    }
  }

  dispose(): void {
    this.cancelReconnect();
    if (this.vpnSub !== undefined) {
      this.vpnSub.cancel();
      this.vpnSub = undefined;
    }
    if (this.settingsSub !== undefined) {
      this.settingsSub.cancel();
      this.settingsSub = undefined;
    }
  }

  /**
   * 回前台 / 状态变化时：隧道该连着却不在 → 按冷却重拉；冷却中 → 定时再查。重试无用 → 把失败交给首页显示。
   * 返回本次的动作（测试用）。
   */
  checkReconnect(): ReconnectAction {
    const vpn = this.vpn;
    if (vpn === undefined || this.busy || this.pendingGeneration !== 0) {
      return ReconnectAction.NONE;
    }
    const phase = vpn.state().value.phase;
    if (phase === VpnPhase.STARTING || phase === VpnPhase.STOPPING) {
      return ReconnectAction.NONE;
    }
    const d = vpn.decide(Date.now());
    switch (d.action) {
      case ReconnectAction.RESTART:
        this.cancelReconnect();
        this.resuming = true;
        vpn.resume('ui').catch((e: Error) => {
          hilog.warn(0x5A50, 'Zephyr', 'resume failed: %{public}s', String(e));
        });
        break;
      case ReconnectAction.WAIT:
        this.cancelReconnect();
        this.reconnectTimer = setTimeout(() => {
          this.reconnectTimer = -1;
          this.checkReconnect();
        }, d.waitMs);
        break;
      default:
        if (d.liveness === Liveness.GAVE_UP && this.resuming && vpn.state().value.phase === VpnPhase.FAILED) {
          this.resuming = false;
          this.engine.reportConnectFailure(errorFromInfo(vpn.state().value.error));
        }
        break;
    }
    return d.action;
  }

  private cancelReconnect(): void {
    if (this.reconnectTimer >= 0) {
      clearTimeout(this.reconnectTimer);
      this.reconnectTimer = -1;
    }
  }

  /**
   * §16.g①：本地代理要密码时，扩展只读凭据（不生成），所以连之前在 UI 进程确保它已存在。失败只记日志：
   * 扩展读不到就不开本地代理（失败关闭，不退回无密码）。
   */
  private async ensureCredential(): Promise<void> {
    const s = this.engine.settings().value;
    if (this.engine.kind !== 'native' || !s.localProxyEnabled || !s.localProxyAuth) {
      return;
    }
    try {
      await this.engine.localProxyCredential();
    } catch (e) {
      hilog.warn(0x5A50, 'Zephyr', 'local proxy credential unavailable: %{public}s', ZephyrError.from(e as Object).message);
    }
  }

  /** §23.c：返回打出的那一行（测试用）；没有订阅 / 没有保留键 / 引擎不支持 → undefined。 */
  async logRuntimeNotes(): Promise<string | undefined> {
    const subs = this.engine.subscriptions().value;
    if (subs.length === 0) {
      return undefined;
    }
    try {
      const line = Diagnostics.runtimeNotesLine(await this.engine.runtimeConfigNotes(subs[0].id));
      if (line !== undefined) {
        hilog.info(0x5A50, 'Zephyr', '%{public}s', line);
      }
      return line;
    } catch (e) {
      return undefined;
    }
  }

  private async engineConnect(): Promise<void> {
    try {
      await this.logRuntimeNotes();
      await this.engine.connect();
    } catch (e) {
      const err = ZephyrError.from(e as Object);
      if (this.vpn !== undefined) {
        await this.vpn.stop();
      }
      this.engine.reportConnectFailure(err);
    }
  }

  private onVpnState(s: VpnState): void {
    const running = s.phase === VpnPhase.RUNNING;
    const down = s.phase === VpnPhase.IDLE || s.phase === VpnPhase.FAILED;
    if (this.pendingGeneration !== 0 && s.generation === this.pendingGeneration) {
      if (running) {
        this.pendingGeneration = 0;
        this.engineConnect();
      } else if (s.phase === VpnPhase.FAILED) {
        this.pendingGeneration = 0;
        this.engine.reportConnectFailure(errorFromInfo(s.error));
      }
    } else if (running) {
      // 扩展已在跑（冷启动接管、看门狗 / 重连拉起）而引擎未连接：接管，不再起一次扩展。
      this.resuming = false;
      const st = this.engine.connectionState().value.status;
      if (this.pendingGeneration === 0 && !this.busy && (st === ConnectionStatus.DISCONNECTED || st === ConnectionStatus.FAILED)) {
        this.engineConnect();
      }
    } else if (down && this.pendingGeneration === 0) {
      if (this.wasRunning) {
        // 扩展被系统 / 别的 VPN 停掉、进程被杀：引擎跟着断开；意图仍 active（不是用户断开）→ 按冷却重拉。
        const st = this.engine.connectionState().value.status;
        if (st === ConnectionStatus.CONNECTED || st === ConnectionStatus.CONNECTING) {
          this.engine.disconnect();
        }
      }
      // 重拉失败 / 冷启动时发现扩展已不在：交给重连判断（不在重连序列里的手动失败 decide 会放弃）。
      this.checkReconnect();
    }
    this.wasRunning = running;
  }
}
