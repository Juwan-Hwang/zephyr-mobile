/*
 * libcore_ohos.so 的唯一静态 import 点。其他代码一律经 NativeEngine.create() 动态 import 本文件，
 * 这样 .so 没打包（entry/libs/<abi>/ 为空）时只是 create() 失败，不会拖垮引用方模块的加载。
 */
import core from 'libcore_ohos.so';
import type {
  FetchTarget, ImportPayload, MihomoClient, MobileCore, UnlockRunner, UnlockSpec as CoreUnlockSpec
} from 'libcore_ohos.so';
import { CoreBindings } from './CoreBindings';

/** .so 加载成功且导出了预期符号。缺库时 NAPI 默认导出为 undefined。 */
export function coreAvailable(): boolean {
  return core !== undefined && core !== null && typeof core.version === 'function';
}

export function coreVersion(): string {
  return core.version();
}

export function openCore(dataDir: string): MobileCore {
  return new core.MobileCore(dataDir);
}

class CoreOhosBindings implements CoreBindings {
  version(): string {
    return core.version();
  }

  openCore(dataDir: string): MobileCore {
    return new core.MobileCore(dataDir);
  }

  mihomoClient(socketPath: string): MihomoClient {
    return new core.MihomoClient(socketPath);
  }

  redactDiagnostic(text: string): string {
    return core.redactDiagnostic(text);
  }

  fetchTarget(url: string): FetchTarget {
    return core.fetchTarget(url);
  }

  isPublicFetchAddress(ip: string): boolean {
    return core.isPublicFetchAddress(ip);
  }

  parseImportPayload(payload: string): ImportPayload {
    return core.parseImportPayload(payload);
  }

  overrideScriptSupported(): boolean {
    try {
      return typeof core.overrideScriptSupported === 'function' && core.overrideScriptSupported();
    } catch (e) {
      return false;
    }
  }

  unlockCatalog(): CoreUnlockSpec[] | undefined {
    if (typeof core.unlockCatalog !== 'function') {
      return undefined;
    }
    return core.unlockCatalog();
  }

  /**
   * UnlockRunner 与 unlockCatalog 同在 core-ohos 的 `unlock` feature 下导出：用函数导出判断（ArkTS 不允许把类当值用，
   * arkts-no-classes-as-obj），构造失败（旧 .so / 导出缺失）也按不可用。
   */
  unlockRunner(): UnlockRunner | undefined {
    if (typeof core.unlockCatalog !== 'function') {
      return undefined;
    }
    try {
      return new core.UnlockRunner();
    } catch (e) {
      return undefined;
    }
  }
}

/** .so 可用时返回绑定，否则 undefined。 */
export function coreBindings(): CoreBindings | undefined {
  return coreAvailable() ? new CoreOhosBindings() : undefined;
}
