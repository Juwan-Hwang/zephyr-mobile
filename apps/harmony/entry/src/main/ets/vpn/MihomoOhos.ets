/*
 * libmihomo_ohos.so（native/mihomo-ohos：dlopen libzmihomo.so 的 napi 薄层）的唯一静态 import 点。
 * 其他代码一律经 MihomoLoader 动态 import 本文件：.so 没打包时只是 install() 返回原因，扩展照旧失败关闭。
 * VPN 扩展进程（内核）用；UI 进程在需要时也加载（已连接时 zm_url_test 测速、§24 解锁检测的探测监听，App 自身不走隧道）。
 */
import mihomo from 'libmihomo_ohos.so';
import type { Traffic } from 'libmihomo_ohos.so';
import { ErrorCode } from '../engine/Model';
import { ZephyrError } from '../engine/ZephyrEngine';
import { MihomoNative, MihomoTraffic, SocketHook } from './MihomoNative';

/** napi 层抛的 Error（未加载、参数含 NUL 等）→ core_crashed。 */
function wrap(e: Object): ZephyrError {
  const msg = e instanceof Error ? (e as Error).message : String(e);
  return new ZephyrError(ErrorCode.CORE_CRASHED, msg);
}

class NapiMihomoNative implements MihomoNative {
  readonly available: boolean = true;

  async start(homeDir: string, configYaml: string, controllerUnix: string): Promise<string | undefined> {
    let r: string | null;
    try {
      r = await mihomo.start(homeDir, configYaml, controllerUnix);
    } catch (e) {
      throw wrap(e as Object);
    }
    return r === null ? undefined : r;
  }

  async reload(configYaml: string): Promise<string | undefined> {
    let r: string | null;
    try {
      r = await mihomo.reload(configYaml);
    } catch (e) {
      throw wrap(e as Object);
    }
    return r === null ? undefined : r;
  }

  stop(): void {
    mihomo.stop();
  }

  running(): boolean {
    return mihomo.running();
  }

  traffic(): MihomoTraffic {
    const t: Traffic = mihomo.traffic();
    const r: MihomoTraffic = { upBps: t.upBps, downBps: t.downBps, upTotal: t.upTotal, downTotal: t.downTotal };
    return r;
  }

  memory(): number {
    return mihomo.memory();
  }

  setMemoryLimit(bytes: number): void {
    try {
      mihomo.setMemoryLimit(bytes);
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  freeOSMemory(): void {
    mihomo.freeOsMemory();
  }

  async urlTest(proxiesJson: string, url: string, timeoutMs: number, concurrency: number): Promise<string> {
    try {
      return await mihomo.urlTest(proxiesJson, url, timeoutMs, concurrency);
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  logs(since: number, minLevel: string, limit: number): string {
    try {
      return mihomo.logs(since, minLevel, limit);
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  version(): string {
    try {
      return mihomo.mihomoVersion();
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  setGeodataTimeout(ms: number): void {
    try {
      mihomo.setGeodataTimeout(ms);
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  setSocketHook(hook: SocketHook | undefined): void {
    try {
      mihomo.setSocketHook(hook === undefined ? null : hook, MihomoOhos.HOOK_TIMEOUT_MS);
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  probeSupported(): boolean {
    try {
      return typeof mihomo.probeSupported === 'function' && mihomo.probeSupported();
    } catch (e) {
      return false;
    }
  }

  probeOpen(proxyJson: string, idleMs: number): string {
    try {
      return mihomo.probeListenerOpen(proxyJson, idleMs);
    } catch (e) {
      throw wrap(e as Object);
    }
  }

  probeClose(id: string): boolean {
    try {
      return typeof mihomo.probeListenerClose === 'function' && mihomo.probeListenerClose(id);
    } catch (e) {
      return false;
    }
  }
}

export class MihomoOhos {
  /** 单个出站 socket 等 protect 的上限；超时拒连（fail-closed）。 */
  static readonly HOOK_TIMEOUT_MS: number = 5000;

  /** napi 模块本身在不在（libmihomo_ohos.so 打包了且导出了预期函数）。 */
  static moduleAvailable(): boolean {
    return mihomo !== undefined && mihomo !== null && typeof mihomo.load === 'function';
  }

  /**
   * 依次试 paths（undefined = 按 soname 在应用库命名空间里找）加载 libzmihomo.so。
   * 成功返回实现；失败返回最后一个错误串（调用方记日志并保持 Stub）。
   */
  static load(paths: (string | undefined)[]): MihomoNative | string {
    if (!MihomoOhos.moduleAvailable()) {
      return 'libmihomo_ohos.so not packaged';
    }
    let last = 'no candidate path';
    for (const p of paths) {
      const err: string | null = mihomo.load(p === undefined ? null : p);
      if (err === null) {
        return new NapiMihomoNative();
      }
      last = err;
    }
    return last;
  }

  static mihomoVersion(): string {
    return mihomo.mihomoVersion();
  }
}
