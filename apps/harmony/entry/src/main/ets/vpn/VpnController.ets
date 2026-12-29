/*
 * UI 侧连接入口（对照 Android ConnectionController）：首页开关 / 以后的卡片、通知都走这里。
 * 平台层先起 VPN 扩展，再由引擎 connect（契约 §11）。扩展在另一个进程，状态经 status.json 回报，这里轮询。
 *
 * - start：写启动意图（active）→ vpnExtension.startVpnExtensionAbility（首次会弹系统授权框）→ STARTING，
 *   等扩展回报 RUNNING / FAILED（超时按失败）。
 * - stop：写意图（active = false，generation +1 让进行中的启动作废）→ stopVpnExtensionAbility → STOPPING → IDLE。
 * - restart：stop 后等 ~500 ms 再 start（VPN 框架 destroy 异步）。
 * - 运行中低频轮询，捕捉系统设置里关掉 VPN / 被别的 VPN 顶掉（扩展 onDestroy 会回报 idle）。
 *
 * 待真机确认：用户拒绝授权时 startVpnExtensionAbility 的错误码。确认前一律报 internal（message 带原始码），
 * 确认后把拒绝码映射到 vpn_permission_denied。
 */
import { common, Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ErrorCode, ProxyMode, Settings, ZephyrErrorInfo } from '../engine/Model';
import { StateStream } from '../engine/Stream';
import { ZephyrError } from '../engine/ZephyrEngine';
import { CoreCall, CoreErrors } from '../engine/CoreErrors';
import { LiveStore, ReloadRequest } from './LiveChannel';
import { SessionOverrideItem, SessionOverridesStore } from './SessionOverrides';
import type { RuntimeHooks } from '../engine/native/NativeEngine';
import {
  IntentAmend, IntentDns, IntentLocalProxy, RECREATE_DELAY_MS, StartIntentInput, StartIntentStore, VPN_ABILITY_NAME, VpnPhase, VpnStatus, VpnStatusStore
} from './StartIntent';

const DOMAIN: number = 0x5A50;
const TAG: string = 'VpnController';
const POLL_FAST_MS: number = 300;
const POLL_SLOW_MS: number = 2000;
const START_TIMEOUT_MS: number = 15000;
const STOP_TIMEOUT_MS: number = 5000;
/** 热重载等扩展回结果的上限：生成配置（千万级库也只取场景节点）+ zm_reload（可能下载 geodata，§20.b 15 s）。 */
const RELOAD_TIMEOUT_MS: number = 25000;
const RELOAD_POLL_MS: number = 100;

export interface VpnState {
  phase: VpnPhase;
  /** 当前意图的 generation（0 = 从没启动过）。 */
  generation: number;
  /** 扩展没建 tun（模拟连接）。 */
  simulated: boolean;
  since?: number;
  error?: ZephyrErrorInfo;
}

export interface VpnStartOptions {
  mode: ProxyMode;
  settings: Settings;
  /** 按需连接 / 系统拉起为 true；用户手动为 false。 */
  auto: boolean;
  /** Mock 引擎 / 调试允许无内核的模拟连接；真实引擎传 false。 */
  allowSimulated: boolean;
  excludedApps?: string[];
}

function errorCodeOf(s: string | undefined): ErrorCode {
  switch (s) {
    case 'vpn_permission_denied':
      return ErrorCode.VPN_PERMISSION_DENIED;
    case 'core_crashed':
      return ErrorCode.CORE_CRASHED;
    case 'subscription_not_found':
      return ErrorCode.SUBSCRIPTION_NOT_FOUND;
    case 'subscription_invalid':
      return ErrorCode.SUBSCRIPTION_INVALID;
    case 'network_unavailable':
      return ErrorCode.NETWORK_UNAVAILABLE;
    case 'storage_full':
      return ErrorCode.STORAGE_FULL;
    case 'not_running':
      return ErrorCode.NOT_RUNNING;
    default:
      return ErrorCode.INTERNAL;
  }
}

/** NativeEngine 的 RuntimeHooks：重载 / 意图改写经本控制器（扩展在另一个进程）。 */
export class VpnRuntimeHooks implements RuntimeHooks {
  private vpn: VpnController;

  constructor(vpn: VpnController) {
    this.vpn = vpn;
  }

  starting(): boolean {
    return this.vpn.state().value.phase === VpnPhase.STARTING;
  }

  tunnelUp(): boolean {
    const p = this.vpn.state().value.phase;
    return p === VpnPhase.STARTING || p === VpnPhase.RUNNING;
  }

  amend(settings: Settings, mode: ProxyMode): void {
    this.vpn.amend(settings, mode);
  }

  reload(onlyIfChanged: boolean): Promise<boolean> {
    return this.vpn.reload(onlyIfChanged);
  }

  setSessionOverrides(items: SessionOverrideItem[]): void {
    this.vpn.setSessionOverrides(items);
  }

  stop(): Promise<void> {
    return this.vpn.stop();
  }
}

export class VpnController {
  private context: common.UIAbilityContext;
  private intents: StartIntentStore;
  private statuses: VpnStatusStore;
  private stateStream: StateStream<VpnState>;
  private live: LiveStore;
  private timer: number = -1;
  private deadline: number = 0;
  /** 热重载串行（HeyDeer #367）：请求文件只有一份，上一个回结果前不写下一个，否则被覆盖的请求永远等不到回应。 */
  private reloadChain: Promise<void> = Promise.resolve();

  constructor(context: common.UIAbilityContext) {
    this.context = context;
    this.intents = new StartIntentStore(context.filesDir);
    this.statuses = new VpnStatusStore(context.filesDir);
    this.live = new LiveStore(context.filesDir);
    const initial: VpnState = { phase: VpnPhase.IDLE, generation: this.intents.generation(), simulated: false };
    this.stateStream = new StateStream<VpnState>(initial);
    // 冷启动 UI 时扩展可能已在跑（上次会话 / 系统拉起）：读一次现状。
    this.syncFromStatus();
  }

  /** 订阅即回放当前值。 */
  state(): StateStream<VpnState> {
    return this.stateStream;
  }

  private want(): Want {
    const w: Want = { bundleName: this.context.applicationInfo.name, abilityName: VPN_ABILITY_NAME };
    return w;
  }

  static intentDns(s: Settings): IntentDns {
    const d: IntentDns = { fakeIp: s.dns.fakeIp, nameservers: s.dns.nameservers.slice(), fallback: s.dns.fallback.slice() };
    return d;
  }

  static intentLocalProxy(s: Settings): IntentLocalProxy | undefined {
    if (!s.localProxyEnabled) {
      return undefined;
    }
    const l: IntentLocalProxy = { port: s.localProxyPort, auth: s.localProxyAuth };
    return l;
  }

  async start(opts: VpnStartOptions): Promise<void> {
    const input: StartIntentInput = {
      active: true,
      auto: opts.auto,
      mode: opts.mode,
      mtu: opts.settings.tun.mtu,
      ipv6: opts.settings.tun.ipv6,
      excludedApps: opts.excludedApps === undefined ? [] : opts.excludedApps,
      allowSimulated: opts.allowSimulated,
      dns: VpnController.intentDns(opts.settings),
      tunStack: opts.settings.tun.stack,
      localProxy: VpnController.intentLocalProxy(opts.settings),
      webrtcLeakProtection: opts.settings.webrtcLeakProtection
    };
    const intent = this.intents.write(input);
    this.set(VpnPhase.STARTING, intent.generation, false, undefined);
    try {
      await vpnExtension.startVpnExtensionAbility(this.want());
    } catch (e) {
      const be = e as BusinessError;
      hilog.error(DOMAIN, TAG, 'startVpnExtensionAbility failed: %{public}d', be.code);
      this.intents.deactivate();
      const err = new ZephyrError(ErrorCode.INTERNAL, 'startVpnExtensionAbility: ' + be.code + ' ' + be.message);
      this.set(VpnPhase.FAILED, intent.generation, false, err.toInfo());
      throw err;
    }
    this.deadline = Date.now() + START_TIMEOUT_MS;
    this.poll(POLL_FAST_MS);
  }

  async stop(): Promise<void> {
    const intent = this.intents.deactivate();
    this.set(VpnPhase.STOPPING, intent.generation, this.stateStream.value.simulated, undefined);
    try {
      await vpnExtension.stopVpnExtensionAbility(this.want());
    } catch (e) {
      // 扩展本来就没在跑：直接算断开。
      const be = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'stopVpnExtensionAbility failed: %{public}d', be.code);
      this.set(VpnPhase.IDLE, intent.generation, false, undefined);
      return;
    }
    this.deadline = Date.now() + STOP_TIMEOUT_MS;
    this.poll(POLL_FAST_MS);
  }

  async restart(opts: VpnStartOptions): Promise<void> {
    await this.stop();
    await new Promise<void>((resolve: () => void) => {
      setTimeout(resolve, RECREATE_DELAY_MS);
    });
    await this.start(opts);
  }

  /** 会话级主机例外交给扩展（重载 / 启动时它重新打开核心，核心不落盘这些）；写失败只记日志。 */
  setSessionOverrides(items: SessionOverrideItem[]): void {
    try {
      new SessionOverridesStore(this.context.filesDir).write(items);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'write session overrides failed');
    }
  }

  /** 改写运行中意图的热生效字段（模式 / DNS / 本地代理 / WebRTC 防泄漏），扩展重启或热重载都按新值。没在跑 → false。 */
  amend(settings: Settings, mode: ProxyMode): boolean {
    const patch: IntentAmend = {
      mode: mode,
      dns: VpnController.intentDns(settings),
      localProxy: VpnController.intentLocalProxy(settings),
      webrtcLeakProtection: settings.webrtcLeakProtection
    };
    return this.intents.amend(patch) !== undefined;
  }

  /**
   * §16.b③ 已连接：请扩展按当前意图重建运行配置并 zm_reload，等它回结果。写请求失败按 §16.b① 的 Io（storage_full / internal）；
   * 扩展回报失败 → 它给的码（生成配置 → storage_full / internal，zm_reload → core_crashed）；超时 / 扩展没了 → core_crashed。
   * 返回 true = 真的 reload 了，false = onlyIfChanged 且配置没变。
   */
  reload(onlyIfChanged: boolean): Promise<boolean> {
    const run = this.reloadChain.then(() => this.reloadOnce(onlyIfChanged));
    this.reloadChain = run.then(() => {}, () => {});
    return run;
  }

  private async reloadOnce(onlyIfChanged: boolean): Promise<boolean> {
    const st = this.stateStream.value;
    if (st.phase !== VpnPhase.RUNNING) {
      throw new ZephyrError(ErrorCode.NOT_RUNNING, 'tunnel not running');
    }
    const prevReq = this.live.readReloadRequest();
    const prevRes = this.live.readReloadResult();
    const seq = Math.max(prevReq === undefined ? 0 : prevReq.seq, prevRes === undefined ? 0 : prevRes.seq) + 1;
    const req: ReloadRequest = { v: 1, generation: st.generation, seq: seq, at: Date.now(), onlyIfChanged: onlyIfChanged };
    try {
      this.live.writeReloadRequest(req);
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.OTHER);
    }
    const deadline = Date.now() + RELOAD_TIMEOUT_MS;
    while (Date.now() < deadline) {
      await new Promise<void>((resolve: () => void) => {
        setTimeout(resolve, RELOAD_POLL_MS);
      });
      const r = this.live.readReloadResult();
      if (r !== undefined && r.seq === seq && r.generation === st.generation) {
        if (r.ok) {
          return !r.skipped;
        }
        throw new ZephyrError(errorCodeOf(r.errorCode), r.errorMessage ?? 'reload failed');
      }
      const s = this.statuses.read();
      if (s !== undefined && (s.generation !== st.generation || s.phase !== VpnPhase.RUNNING)) {
        throw new ZephyrError(ErrorCode.CORE_CRASHED, 'tunnel stopped during reload');
      }
    }
    throw new ZephyrError(ErrorCode.CORE_CRASHED, 'reload timed out');
  }

  /** 页面销毁 / 进程退到后台时停轮询（状态以 status.json 为准，回前台再 syncFromStatus）。 */
  dispose(): void {
    this.cancelPoll();
  }

  /** 读一次 status.json 并合并到状态流；运行中则继续低频轮询。 */
  syncFromStatus(): void {
    const intent = this.intents.read();
    const s = this.statuses.read();
    if (intent === undefined || s === undefined || s.generation !== intent.generation) {
      return;
    }
    this.apply(s);
    if (s.phase === VpnPhase.RUNNING) {
      this.poll(POLL_SLOW_MS);
    }
  }

  private set(phase: VpnPhase, generation: number, simulated: boolean, error: ZephyrErrorInfo | undefined): void {
    const prev = this.stateStream.value;
    const st: VpnState = {
      phase: phase,
      generation: generation,
      simulated: simulated,
      since: phase === VpnPhase.RUNNING ? (prev.phase === VpnPhase.RUNNING && prev.since !== undefined ? prev.since : Date.now()) : undefined,
      error: error
    };
    this.stateStream.value = st;
  }

  private apply(s: VpnStatus): void {
    const prev = this.stateStream.value;
    if (prev.phase === s.phase && prev.generation === s.generation && prev.simulated === s.simulated) {
      return;
    }
    let err: ZephyrErrorInfo | undefined = undefined;
    if (s.phase === VpnPhase.FAILED) {
      const e = new ZephyrError(errorCodeOf(s.errorCode), s.errorMessage);
      err = e.toInfo();
    }
    this.set(s.phase, s.generation, s.simulated, err);
  }

  private cancelPoll(): void {
    if (this.timer >= 0) {
      clearTimeout(this.timer);
      this.timer = -1;
    }
  }

  private poll(interval: number): void {
    this.cancelPoll();
    this.timer = setTimeout(() => {
      this.timer = -1;
      this.tick();
    }, interval);
  }

  private tick(): void {
    const cur = this.stateStream.value;
    const s = this.statuses.read();
    if (s !== undefined && s.generation === cur.generation) {
      this.apply(s);
    }
    const now = this.stateStream.value;
    switch (now.phase) {
      case VpnPhase.STARTING:
      case VpnPhase.STOPPING:
        if (Date.now() > this.deadline) {
          if (now.phase === VpnPhase.STOPPING) {
            this.set(VpnPhase.IDLE, now.generation, false, undefined);
          } else {
            const e = new ZephyrError(ErrorCode.INTERNAL, 'vpn extension did not report in time');
            this.set(VpnPhase.FAILED, now.generation, false, e.toInfo());
          }
          return;
        }
        this.poll(POLL_FAST_MS);
        return;
      case VpnPhase.RUNNING:
        this.poll(POLL_SLOW_MS);
        return;
      default:
        return;
    }
  }
}
