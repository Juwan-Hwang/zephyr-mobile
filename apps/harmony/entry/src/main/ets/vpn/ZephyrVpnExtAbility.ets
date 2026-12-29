/*
 * VPN 扩展（独立 :vpn 进程）：读启动意图 → 建 tun → 交给 TunBridge（嵌入式 mihomo）。对照 Android ZephyrVpnService。
 *
 * 生命周期：
 * - onCreate：读 StartIntent。无意图 / active = false（用户已断开，却被系统拉起）→ 回报 idle 并自行停止。
 * - 启动：等够上一个实例销毁后 ~500 ms（VPN 框架的 destroy 是异步的，立刻 create 会撞 2203002「VPN 已存在」）→
 *   protectProcessNet（本进程之后建的 socket 绕过隧道）→ create(VpnConfig) 拿 fd → bridge.start(fd)。
 *   每个 await 之后核对 generation：UI 又写了新意图（断开 / 重连）就放弃本轮。
 * - onDestroy：停 bridge → destroy 连接（回收 fd；fd 系统所有，本进程从不 close）→ 回报 idle + destroyedAt。
 *
 * 运行时配置：真实引擎（intent.allowSimulated = false）时先 MihomoLoader.install()（libmihomo_ohos.so → dlopen
 * libzmihomo.so → Mihomo.set），在本进程打开核心（CoreRuntimeConfig）并用 runtimeConfig(fd) 生成配置 → zm_start；
 * 内核胶水加载失败时走 ConfigProbeTunBridge（建 tun、生成配置后失败关闭）。Mock 引擎不加载内核。
 * 出站 socket：protectProcessNet 之外，NativeTunBridge 时再装 zm_set_socket_hook → VpnConnection.protect(fd)
 * （TunBridges.SOCKET_PROTECT；逐 socket 绑物理网络，失败 / 超时拒连）。
 * 运行中（M1c）：LiveSampler 1 Hz 写流量 / 用量 / 内核日志，4 Hz 读 UI 的热重载请求（reloadWith → NativeTunBridge.reload）；
 * zm_start 前 prepareGeodata（rawfile 快照 → seedKernelGeodata → geodata 超时）。文件格式见 LiveChannel.ets。
 * 待办（需真机 / 内核）：
 * 按需连接、受信任 Wi‑Fi、网络切换 closeAll、通知同步、场景故障探测都还没接（Android 在 ZephyrVpnService 里）。
 * 服务卡片：RUNNING 期间每 CARD_LIVE_REFRESH_MS 读快照推一次卡片（§17.c / #297），teardown 时停。
 * 被杀重连（M3）：RUNNING 期间每 HEARTBEAT_MS 重写 status.json（at = 心跳）。进程被杀时 onDestroy 不会跑、状态停在 running，
 * UI 进程与看门狗据心跳过期判断“已不在”（Reconnect.ets）。onDestroy 照旧回报 idle：意图仍 active 时由它们按冷却重拉。
 */
import { Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { vpnExtension, VpnExtensionAbility } from '@kit.NetworkKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ErrorCode } from '../engine/Model';
import { ZephyrError } from '../engine/ZephyrEngine';
import { Mihomo, MihomoNative } from './MihomoNative';
import { MihomoLoader } from './MihomoLoader';
import {
  RECREATE_DELAY_MS, StartIntent, StartIntentStore, VPN_ABILITY_NAME, VpnPhase, VpnStatusStore
} from './StartIntent';
import { NativeTunBridge, RuntimeConfigProvider, SimulatedTunBridge, TunBridge, TunBridges } from './TunBridge';
import { buildVpnConfig } from './VpnConfigBuilder';
import { CoreRuntimeConfig } from './CoreRuntimeConfig';
import { BundledGeodata } from './BundledGeodata';
import { LiveSampler, ReloadOutcome } from './LiveSampler';
import { CoreCall, CoreErrors } from '../engine/CoreErrors';
import type { MobileCore, TraceTarget as CoreTraceTarget } from 'libcore_ohos.so';
import { SessionOverridesStore } from './SessionOverrides';
import { CARD_LIVE_REFRESH_MS } from '../widget/CardSnapshot';
import { CardPush } from '../widget/CardPush';
import { CardSnapshot, CardSnapshots } from '../widget/CardSnapshot';
import { HEARTBEAT_MS } from './Reconnect';

const DOMAIN: number = 0x5A50;
const TAG: string = 'ZephyrVpnExt';
/** create 撞上「VPN 已存在」（2203002）时：destroy → 等 RECREATE_DELAY_MS → 再试一次。 */
const ERR_VPN_EXISTS: number = 2203002;

function sleep(ms: number): Promise<void> {
  return new Promise<void>((resolve: () => void) => {
    setTimeout(resolve, ms);
  });
}

class Cancelled extends Error {
  constructor() {
    super('superseded');
    this.name = 'Cancelled';
  }
}

export default class ZephyrVpnExtAbility extends VpnExtensionAbility {
  private conn: vpnExtension.VpnConnection | undefined = undefined;
  private bridge: TunBridge = new SimulatedTunBridge();
  private intents: StartIntentStore | undefined = undefined;
  private status: VpnStatusStore | undefined = undefined;
  private generation: number = 0;
  private stopped: boolean = false;
  private simulated: boolean = false;
  private cardTimer: number = -1;
  private heartbeatTimer: number = -1;

  /** 运行时配置来源（core-ohos runtimeConfig，见 CoreRuntimeConfig）；undefined → Simulated / 失败。 */
  private configProvider: RuntimeConfigProvider | undefined = undefined;
  private core: MobileCore | undefined = undefined;
  /** 流量 / 用量 / 日志采样与热重载轮询（LiveSampler，文件见 LiveChannel）。 */
  private sampler: LiveSampler | undefined = undefined;

  onCreate(want: Want): void {
    const filesDir = this.context.filesDir;
    this.intents = new StartIntentStore(filesDir);
    this.status = new VpnStatusStore(filesDir);
    const intent = this.intents.read();
    if (intent === undefined || !intent.active) {
      hilog.info(DOMAIN, TAG, 'no active start intent; stopping');
      this.report(intent === undefined ? 0 : intent.generation, VpnPhase.IDLE);
      this.stopSelf();
      return;
    }
    this.generation = intent.generation;
    this.report(intent.generation, VpnPhase.STARTING);
    this.start(intent).catch((e: Error) => {
      if (e instanceof Cancelled || this.stopped) {
        hilog.info(DOMAIN, TAG, 'start superseded (gen %{public}d)', intent.generation);
        return;
      }
      const ze = ZephyrError.from(e);
      hilog.error(DOMAIN, TAG, 'start failed: %{public}s %{public}s', ze.code, ze.message);
      const smp = this.sampler;
      if (smp !== undefined) {
        // 日志页看得到为什么没连上（内核行 + 扩展这一行）。
        smp.drainLogs();
        smp.log('error', 'start failed: ' + ze.code + ' ' + ze.message);
      }
      this.teardown().finally(() => {
        this.report(intent.generation, VpnPhase.FAILED, ze.code, ze.message);
        this.stopSelf();
      });
    });
  }

  onDestroy(): void {
    this.stopped = true;
    const gen = this.generation;
    this.teardown().finally(() => {
      // 启动失败时 FAILED 已写入同一 generation：不要用 IDLE 覆盖，UI 才能看到失败原因。
      const cur = this.status === undefined ? undefined : this.status.read();
      if (cur !== undefined && cur.generation === gen && cur.phase === VpnPhase.FAILED) {
        return;
      }
      // stop 会先把 generation +1 再 STOPPING：用最新意图的 generation 确认，控制器才不用等 5 s 超时。
      const latest = this.intents === undefined ? gen : Math.max(gen, this.intents.generation());
      this.report(latest, VpnPhase.IDLE, undefined, undefined, Date.now());
    });
  }

  private async start(intent: StartIntent): Promise<void> {
    await this.waitRecreateGap();
    this.check(intent.generation);

    const filesDir = this.context.filesDir;
    if (!intent.allowSimulated) {
      // 真实引擎：装内核胶水（失败只记日志，下面 pick 出 ConfigProbe → 失败关闭）。Mock 引擎不加载 73 MB 的内核。
      await MihomoLoader.install();
      this.check(intent.generation);
    }
    const mihomo = Mihomo.get();
    const sampler = new LiveSampler(filesDir, intent.generation);
    this.sampler = sampler;
    sampler.prepare(mihomo);
    // Mock 引擎（允许模拟）且没有内核时不必打开核心（千万级节点库的 mmap 不白占扩展进程内存）。
    if (!intent.allowSimulated || mihomo.available) {
      const core = await CoreRuntimeConfig.load(filesDir);
      this.check(intent.generation);
      this.core = core;
      if (core !== undefined) {
        this.applySessionOverrides(core);
      }
      const cred = core !== undefined ? await CoreRuntimeConfig.credentialFor(intent) : undefined;
      this.check(intent.generation);
      this.configProvider = core !== undefined ? CoreRuntimeConfig.provider(core, intent, cred) : undefined;
    }
    const home = TunBridges.homeDir(filesDir);
    this.bridge = TunBridges.pick(mihomo, home, this.configProvider, intent.allowSimulated);
    if (this.bridge instanceof NativeTunBridge) {
      (this.bridge as NativeTunBridge).prepare = () => this.prepareGeodata(mihomo, home);
    }
    hilog.info(DOMAIN, TAG, 'bridge %{public}s (mihomo napi %{public}s)', this.bridge.name,
      mihomo.available ? 'available' : 'missing');
    if (!this.bridge.createsTun) {
      if (!intent.allowSimulated) {
        // Release 不装：没有隧道就不能显示“已连接”而流量直连。
        throw new ZephyrError(ErrorCode.CORE_CRASHED, 'native core not packaged');
      }
      this.simulated = true;
      hilog.warn(DOMAIN, TAG, 'simulated tunnel (no core); no tun created');
      this.report(intent.generation, VpnPhase.RUNNING);
      this.startCardLoop();
      this.startHeartbeat(intent.generation);
      return;
    }

    const conn = vpnExtension.createVpnConnection(this.context);
    this.conn = conn;
    // 本进程（ArkTS / libc / 内核）之后建的 socket 都绕过隧道，免得内核出站又进 tun。
    await conn.protectProcessNet();
    this.check(intent.generation);

    const fd = await this.createTun(conn, buildVpnConfig(intent, this.context.applicationInfo.name));
    this.check(intent.generation);
    hilog.info(DOMAIN, TAG, 'tun created fd=%{public}d', fd);
    if (this.bridge instanceof NativeTunBridge && TunBridges.SOCKET_PROTECT) {
      this.installSocketProtect(mihomo, conn);
    }

    // 持本次启动的 bridge：teardown 会把 this.bridge 换成 Simulated，补停必须停原来这个（HeyDeer #357）。
    const startedBridge = this.bridge;
    const err = await startedBridge.start(fd);
    try {
      this.check(intent.generation);
    } catch (e) {
      // 启动途中被销毁 / 被新意图取代：teardown 可能早于 zm_start 返回，这里补停，免得内核留在后台跑。
      startedBridge.stop();
      throw e as Error;
    }
    if (err !== undefined) {
      throw new ZephyrError(ErrorCode.CORE_CRASHED, err);
    }
    const native = this.bridge instanceof NativeTunBridge ? this.bridge as NativeTunBridge : undefined;
    sampler.start(native === undefined ? undefined : (onlyIfChanged: boolean) => this.reloadWith(native, onlyIfChanged));
    sampler.log('info', 'tunnel running (' + this.bridge.name + ')');
    this.report(intent.generation, VpnPhase.RUNNING);
    this.startCardLoop();
    this.startHeartbeat(intent.generation);
  }

  /**
   * §20.d，每次 zm_start 前：rawfile 快照里内核目录缺的拷进去 → seedKernelGeodata（核心 geo/ 下已有的）→ 快照与 ASN.mmdb / GeoIP.dat
   * 都在时 zm_set_geodata_timeout(0)（不联网），否则默认 15 s。都不阻断启动：仍缺时 zm_start 报 `geodata missing:`。
   */
  private async prepareGeodata(mihomo: MihomoNative, home: string): Promise<void> {
    const rm = this.context.resourceManager;
    const bundled = BundledGeodata.bundled(rm);
    const copied = BundledGeodata.install(rm, home, (name: string, e: Object) => {
      this.extLog('warning', 'geodata copy failed: ' + name + ': ' + (e instanceof Error ? (e as Error).message : String(e)));
    });
    if (copied.length > 0) {
      this.extLog('info', 'geodata installed: ' + copied.join(', '));
    }
    const core = this.core;
    if (core !== undefined) {
      try {
        const seeded = await core.seedKernelGeodata(home);
        if (seeded.length > 0) {
          this.extLog('info', 'geodata seeded: ' + seeded.join(', '));
        }
      } catch (e) {
        this.extLog('warning', 'seedKernelGeodata failed: ' + CoreErrors.from(e as Object, CoreCall.OTHER).message);
      }
    }
    try {
      mihomo.setGeodataTimeout(BundledGeodata.timeoutIn(bundled, home));
    } catch (e) {
      // 旧库没有该符号：保持默认。
    }
  }

  /**
   * UI 的热重载请求（LiveSampler 轮询 reload.json）：重读意图（UI 已 amend 热生效字段）→ 新配置来源 → 同一 tun fd 重建配置
   * → zm_reload。§16.b③：生成配置失败按 §16.b① 分码（多为 storage_full / internal），zm_reload 失败 core_crashed。
   */
  private async reloadWith(bridge: NativeTunBridge, onlyIfChanged: boolean): Promise<ReloadOutcome> {
    const core = this.core;
    const intent = this.intents === undefined ? undefined : this.intents.read();
    if (core === undefined || intent === undefined || !intent.active || intent.generation !== this.generation) {
      const o: ReloadOutcome = { skipped: false, error: new ZephyrError(ErrorCode.NOT_RUNNING, 'tunnel not running') };
      return o;
    }
    // 核心在打开时读入订阅 / 场景 / 例外：UI 在连接中改过之后，启动时打开的那份已过期，每次重载请求重新打开一份（HeyDeer #357）。
    const fresh = await CoreRuntimeConfig.load(this.context.filesDir);
    if (fresh === undefined) {
      // 重新打开失败不能拿旧实例顶替：旧实例没有 UI 刚写入的订阅 / 场景 / 例外，报成功会让 UI 不回滚（HeyDeer #362）。
      const f: ReloadOutcome = { skipped: false, error: new ZephyrError(ErrorCode.INTERNAL, 'reload: core reopen failed') };
      return f;
    }
    const live = fresh;
    this.core = live;
    this.applySessionOverrides(fresh);
    const cred = await CoreRuntimeConfig.credentialFor(intent);
    const r = await bridge.reload(CoreRuntimeConfig.provider(live, intent, cred), onlyIfChanged);
    if (r.error === undefined) {
      const o: ReloadOutcome = { skipped: r.skipped };
      return o;
    }
    const err = r.configError !== undefined ? CoreErrors.from(r.configError, CoreCall.OTHER)
      : new ZephyrError(ErrorCode.CORE_CRASHED, r.error);
    const o: ReloadOutcome = { skipped: false, error: err };
    return o;
  }

  /** 会话级主机例外不落盘：重新打开的核心按 UI 写的 session-overrides.json 补上（persistent=false），再生成配置。 */
  private applySessionOverrides(core: MobileCore): void {
    const items = new SessionOverridesStore(this.context.filesDir).read();
    for (const it of items) {
      try {
        core.overrideHost(it.host, it.target as CoreTraceTarget, it.sceneId, false);
      } catch (e) {
        this.extLog('warning', 'session override failed: ' + it.host + ': ' + CoreErrors.from(e as Object, CoreCall.OTHER).message);
      }
    }
  }

  private extLog(level: string, message: string): void {
    hilog.info(DOMAIN, TAG, '%{public}s', message);
    const s = this.sampler;
    if (s !== undefined) {
      s.log(level, message);
    }
  }

  /** mihomo 的每个出站 socket 先 protect(fd)（绑物理网络，不回环进 tun）；protect 失败按拒连（fail-closed）。 */
  private installSocketProtect(mihomo: MihomoNative, conn: vpnExtension.VpnConnection): void {
    let warned = 0;
    mihomo.setSocketHook((fd: number, network: string): Promise<boolean> => {
      return conn.protect(fd).then((): boolean => true).catch((e: BusinessError): boolean => {
        if (warned < 5) {
          warned++;
          hilog.warn(DOMAIN, TAG, 'protect(%{public}d %{public}s) failed: %{public}d', fd, network, e.code);
        }
        return false;
      });
    });
    hilog.info(DOMAIN, TAG, 'socket protect hook installed');
  }

  private startCardLoop(): void {
    if (this.cardTimer >= 0) {
      return;
    }
    const dir = this.context.filesDir;
    // M3：隧道在跑就以已连接推卡片（看门狗重拉时 UI 进程可能不在，快照停在“未连接”）；进入 RUNNING 先推一次。
    const fix = (s: CardSnapshot): CardSnapshot => {
      // 用户刚断开（意图已 inactive / 换代）时不改，免得把 UI 刚写的“未连接”翻回去。
      const cur = this.intents === undefined ? undefined : this.intents.read();
      if (this.stopped || cur === undefined || !cur.active || cur.generation !== this.generation) {
        return s;
      }
      return CardSnapshots.running(s, this.str($r('app.string.common_status_connected')), this.str($r('app.string.term_disconnect')));
    };
    const tick = () => {
      try {
        CardPush.republish(dir, fix);
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'card republish failed');
      }
    };
    tick();
    this.cardTimer = setInterval(tick, CARD_LIVE_REFRESH_MS);
  }

  /** 心跳：同一 generation 仍在运行就重写 RUNNING（at 更新）；被新意图取代 / 已销毁则停。 */
  private startHeartbeat(gen: number): void {
    if (this.heartbeatTimer >= 0) {
      return;
    }
    this.heartbeatTimer = setInterval(() => {
      if (this.stopped || gen !== this.generation) {
        this.stopHeartbeat();
        return;
      }
      this.report(gen, VpnPhase.RUNNING);
    }, HEARTBEAT_MS);
  }

  private stopHeartbeat(): void {
    if (this.heartbeatTimer >= 0) {
      clearInterval(this.heartbeatTimer);
      this.heartbeatTimer = -1;
    }
  }

  private str(r: Resource): string {
    try {
      return this.context.resourceManager.getStringSync(r.id);
    } catch (e) {
      return '';
    }
  }

  private stopCardLoop(): void {
    if (this.cardTimer >= 0) {
      clearInterval(this.cardTimer);
      this.cardTimer = -1;
    }
  }

  private async createTun(conn: vpnExtension.VpnConnection, cfg: vpnExtension.VpnConfig): Promise<number> {
    try {
      return await conn.create(cfg);
    } catch (e) {
      const be = e as BusinessError;
      if (be.code !== ERR_VPN_EXISTS) {
        throw new ZephyrError(ErrorCode.INTERNAL, 'vpn create failed: ' + be.code + ' ' + be.message);
      }
      hilog.warn(DOMAIN, TAG, 'vpn exists; destroy and retry once');
      try {
        await conn.destroy();
      } catch (ignored) {
        // 再试一次 create，失败就照常报错。
      }
      await sleep(RECREATE_DELAY_MS);
      return await conn.create(cfg);
    }
  }

  /** 上一个实例 destroyedAt 距今不足 RECREATE_DELAY_MS 时补足。 */
  private async waitRecreateGap(): Promise<void> {
    const s = this.status === undefined ? undefined : this.status.read();
    if (s === undefined || s.destroyedAt === undefined) {
      return;
    }
    const wait = s.destroyedAt + RECREATE_DELAY_MS - Date.now();
    if (wait > 0 && wait <= RECREATE_DELAY_MS) {
      await sleep(wait);
    }
  }

  /** 被新意图取代（或已销毁）就中止本轮启动。 */
  private check(gen: number): void {
    if (this.stopped || gen !== this.generation) {
      throw new Cancelled();
    }
    const cur = this.intents === undefined ? undefined : this.intents.read();
    if (cur === undefined || cur.generation !== gen || !cur.active) {
      throw new Cancelled();
    }
  }

  private async teardown(): Promise<void> {
    this.stopCardLoop();
    this.stopHeartbeat();
    const smp = this.sampler;
    if (smp !== undefined) {
      smp.stop();
    }
    this.bridge.stop();
    this.bridge = new SimulatedTunBridge();
    try {
      // 卸钩子在 destroy 之前：之后不会再有 protect 调到已销毁的连接上。
      Mihomo.get().setSocketHook(undefined);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'socket hook uninstall failed');
    }
    const conn = this.conn;
    this.conn = undefined;
    if (conn !== undefined) {
      try {
        await conn.destroy();
      } catch (e) {
        hilog.warn(DOMAIN, TAG, 'vpn destroy failed');
      }
    }
  }

  private report(gen: number, phase: VpnPhase, code?: string, message?: string, destroyedAt?: number): void {
    if (this.status === undefined) {
      return;
    }
    try {
      this.status.write(gen, phase, this.simulated, code, message, destroyedAt);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'status write failed');
    }
  }

  private stopSelf(): void {
    const want: Want = { bundleName: this.context.applicationInfo.name, abilityName: VPN_ABILITY_NAME };
    vpnExtension.stopVpnExtensionAbility(want).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'stopVpnExtensionAbility failed: %{public}d', e.code);
    });
  }
}
