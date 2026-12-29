/*
 * VPN 扩展进程里的运行时配置来源（Android CoreEngine.runtimeConfig 的等价物）：在扩展进程里打开与 UI 同一个核心目录
 * （filesDir/core），取生效订阅（列表第一个），按启动意图 + tun fd 组 RuntimeOptions，调 core-ohos runtimeConfig。
 * 每次生成前按 §23.c 打一行 runtimeConfigNotes（info，只有键名）。
 *
 * 只经 CoreOhos.ets 动态 import libcore_ohos.so：.so 没打包时 load() 返回 undefined，扩展照旧走 Simulated / 失败分支。
 *
 * 设置来源：启动意图（UI 连接时写入 mode / mtu / ipv6 / DNS / TUN 栈 / 本地代理，见 StartIntent）叠在 §16.c 默认值上
 * （settingsOf）；旧意图没有这些字段时就是默认值。
 * 本地代理开了鉴权时需要凭据（LocalProxyCredentials：Asset 里的 `zephyr:<24>`，扩展只读 peek）：读不到就不开本地代理
 * 并打警告，不退回无鉴权监听。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { defaultSettings, Settings, TunStack } from '../engine/Model';
import { Diagnostics } from '../engine/Diagnostics';
import { CoreCall, CoreErrors } from '../engine/CoreErrors';
import { CoreBindings, coreDirOf } from '../engine/native/CoreBindings';
import { IntentLocalProxy, StartIntent } from './StartIntent';
import { LocalProxyCredentials } from './LocalProxyCredentials';
import { RuntimeConfigProvider, TunBridges } from './TunBridge';
import type {
  LocalProxy, MobileCore, ProxyMode as CoreProxyMode, RuntimeOptions, TunStackKind
} from 'libcore_ohos.so';

const DOMAIN: number = 0x5A50;
const TAG: string = 'ZephyrVpnExt';

export class CoreRuntimeConfig {
  /** mihomo 启动日志级别（§16.h：默认 info，日志页选 debug 时由 MihomoClient 临时调高）。 */
  static readonly LOG_LEVEL: string = 'info';

  static coreMode(mode: string): CoreProxyMode {
    if (mode === 'global') {
      return 'global';
    }
    if (mode === 'direct') {
      return 'direct';
    }
    return 'rule';
  }

  static stack(s: TunStack): TunStackKind {
    if (s === TunStack.SYSTEM) {
      return 'system';
    }
    if (s === TunStack.MIXED) {
      return 'mixed';
    }
    return 'gvisor';
  }

  static stackOf(s: string | undefined, fallback: TunStack): TunStack {
    if (s === 'system') {
      return TunStack.SYSTEM;
    }
    if (s === 'gvisor') {
      return TunStack.GVISOR;
    }
    if (s === 'mixed') {
      return TunStack.MIXED;
    }
    return fallback;
  }

  /** 纯函数：启动意图里的设置叠在 §16.c 默认值上（缺省字段保持默认）。 */
  static settingsOf(intent: StartIntent): Settings {
    const s = defaultSettings();
    s.tun.mtu = intent.mtu;
    s.tun.ipv6 = intent.ipv6;
    s.tun.stack = CoreRuntimeConfig.stackOf(intent.tunStack, s.tun.stack);
    s.dns.ipv6 = intent.ipv6;
    if (intent.dns !== undefined) {
      s.dns.fakeIp = intent.dns.fakeIp;
      s.dns.nameservers = intent.dns.nameservers.slice();
      s.dns.fallback = intent.dns.fallback.slice();
    }
    s.webrtcLeakProtection = intent.webrtcLeakProtection === true;
    const lp: IntentLocalProxy | undefined = intent.localProxy;
    s.localProxyEnabled = lp !== undefined;
    if (lp !== undefined) {
      s.localProxyPort = lp.port;
      s.localProxyAuth = lp.auth;
    }
    return s;
  }

  /** 本地代理：关 → undefined；要鉴权但没有凭据 → undefined（调用方打警告，不退回无鉴权）。 */
  static localProxy(settings: Settings, credential: string | undefined): LocalProxy | undefined {
    if (!settings.localProxyEnabled) {
      return undefined;
    }
    if (settings.localProxyAuth) {
      if (credential === undefined || credential.length === 0) {
        return undefined;
      }
      const a: LocalProxy = { port: settings.localProxyPort, auth: credential };
      return a;
    }
    const l: LocalProxy = { port: settings.localProxyPort };
    return l;
  }

  /**
   * 纯函数（node 侧对拍）：意图 + 设置 + tun fd → RuntimeOptions。fd < 0 → 不带 fileDescriptor（仅本地代理，调试用）。
   * credential：本地代理需要密码时的 `zephyr:<24>`；缺了本地代理不开。
   */
  static options(intent: StartIntent, settings: Settings, tunFd: number, controllerSocket: string,
    credential?: string): RuntimeOptions {
    const o: RuntimeOptions = {
      dns: {
        fakeIp: settings.dns.fakeIp,
        nameservers: settings.dns.nameservers.slice(),
        fallback: settings.dns.fallback.slice(),
        ipv6: intent.ipv6
      },
      tun: {
        stack: CoreRuntimeConfig.stack(settings.tun.stack),
        mtu: TunBridges.clampMtu(intent.mtu),
        ipv6: intent.ipv6,
        // §16.a⑦：移动端 strict-route 无效，由系统 VPN 框架管路由。
        strictRoute: false,
        fileDescriptor: tunFd >= 0 ? tunFd : undefined
      },
      mode: CoreRuntimeConfig.coreMode(intent.mode),
      controllerSocket: controllerSocket,
      // 鸿蒙不给扩展进程识别连接所属应用的能力。
      findProcess: false,
      logLevel: CoreRuntimeConfig.LOG_LEVEL,
      localProxy: CoreRuntimeConfig.localProxy(settings, credential),
      // §28.c：开启时 core 在 rules 最前面让 STUN UDP 3478 / 19302 走严格代理目标。
      webrtcLeakProtection: settings.webrtcLeakProtection,
      // §25.f / §25.g：内核目录（zm_start 的 home_dir = 控制 socket 所在目录，BundledGeodata 在启动前把 GeoSite.dat 放进去），
      // core 据此判断有没有 GeoSite.dat 来选 DNS 分流策略（同 Android controllerSocket(ctx).parentFile）。
      kernelHome: CoreRuntimeConfig.kernelHomeOf(controllerSocket)
    };
    return o;
  }

  /** §25.f：控制 socket（`<home>/ctl.sock`）所在目录即 mihomo 内核目录；没有目录部分 → undefined（core 回落到后缀策略）。 */
  static kernelHomeOf(controllerSocket: string): string | undefined {
    const i = controllerSocket.lastIndexOf('/');
    if (i <= 0) {
      return undefined;
    }
    return controllerSocket.substring(0, i);
  }

  /** 加载 core-ohos 并打开核心目录；.so 未打包 / 打不开 → undefined（只记日志）。 */
  static async load(filesDir: string): Promise<MobileCore | undefined> {
    let b: CoreBindings | undefined = undefined;
    try {
      const m = await import('../engine/native/CoreOhos');
      b = m.coreBindings();
    } catch (e) {
      b = undefined;
    }
    if (b === undefined) {
      hilog.warn(DOMAIN, TAG, 'libcore_ohos.so not packaged; no runtime config');
      return undefined;
    }
    try {
      return b.openCore(coreDirOf(filesDir));
    } catch (e) {
      hilog.error(DOMAIN, TAG, 'open core failed: %{public}s', CoreErrors.from(e as Object, CoreCall.OTHER).message);
      return undefined;
    }
  }

  /** RuntimeConfigProvider：resolve undefined = 没有订阅；失败抛 ZephyrError（§16.b①）。 */
  /** 本地代理要密码时从 Asset 读凭据（扩展只读）；不需要 / 读不到 → undefined。 */
  static async credentialFor(intent: StartIntent): Promise<string | undefined> {
    const s = CoreRuntimeConfig.settingsOf(intent);
    if (!s.localProxyEnabled || !s.localProxyAuth) {
      return undefined;
    }
    return LocalProxyCredentials.device().peek();
  }

  static provider(core: MobileCore, intent: StartIntent, credential?: string): RuntimeConfigProvider {
    return async (tunFd: number, controllerUnix: string): Promise<string | undefined> => {
      let subId = '';
      try {
        const subs = core.subscriptions();
        if (subs.length === 0) {
          return undefined;
        }
        subId = subs[0].id;
        const line = Diagnostics.runtimeNotesLine(core.runtimeConfigNotes(subId));
        if (line !== undefined) {
          hilog.info(DOMAIN, TAG, '%{public}s', line);
        }
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.OTHER);
      }
      const settings = CoreRuntimeConfig.settingsOf(intent);
      if (settings.localProxyEnabled && settings.localProxyAuth && credential === undefined) {
        hilog.warn(DOMAIN, TAG, 'local proxy needs a password but no credential is readable; local proxy off');
      }
      const opts = CoreRuntimeConfig.options(intent, settings, tunFd, controllerUnix, credential);
      try {
        const yaml = await core.runtimeConfig(subId, opts);
        hilog.info(DOMAIN, TAG, 'runtime config built: %{public}d bytes, tun fd %{public}d', yaml.length, tunFd);
        return yaml;
      } catch (e) {
        throw CoreErrors.from(e as Object, CoreCall.OTHER);
      }
    };
  }
}
