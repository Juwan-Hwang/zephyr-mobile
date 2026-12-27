/*
 * 扩展进程里装上真实的 MihomoNative：动态 import MihomoOhos（libmihomo_ohos.so 没打包时 import 本身不会拖垮扩展），
 * dlopen libzmihomo.so（先按 soname，再按应用库目录的绝对路径），成功则 Mihomo.set(...)。
 * 失败只记日志，Mihomo.get() 仍是 Stub（available = false）→ 真实引擎走 ConfigProbeTunBridge 失败关闭。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { Mihomo, MihomoNative } from './MihomoNative';

const DOMAIN: number = 0x5A50;
const TAG: string = 'ZephyrVpnExt';

export class MihomoLoader {
  /** 应用沙箱里原生库目录（HAP 的 libs/arm64-v8a 安装后的位置）；soname 查找失败时的后备。 */
  static readonly LIB_DIRS: string[] = ['/data/storage/el1/bundle/libs/arm64'];

  /** 返回 undefined = 已装好（或之前装过），否则失败原因。 */
  static async install(): Promise<string | undefined> {
    if (Mihomo.get().available) {
      return undefined;
    }
    const paths: (string | undefined)[] = [undefined];
    for (const d of MihomoLoader.LIB_DIRS) {
      paths.push(d + '/libzmihomo.so');
    }
    let r: MihomoNative | string;
    try {
      const m = await import('./MihomoOhos');
      r = m.MihomoOhos.load(paths);
    } catch (e) {
      r = 'import libmihomo_ohos.so failed: ' + (e instanceof Error ? (e as Error).message : String(e));
    }
    if (typeof r === 'string') {
      hilog.error(DOMAIN, TAG, 'mihomo napi unavailable: %{public}s', r);
      return r;
    }
    Mihomo.set(r);
    let v = '?';
    try {
      v = r.version();
    } catch (e) {
      v = 'version failed';
    }
    hilog.info(DOMAIN, TAG, 'mihomo napi loaded: %{public}s', v);
    return undefined;
  }
}
