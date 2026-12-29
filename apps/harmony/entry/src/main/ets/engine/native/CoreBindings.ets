/*
 * libcore_ohos.so 的模块级入口，经 CoreOhos.ets（唯一静态 import .so 的文件）实现。NativeEngine 只依赖这个接口，
 * .so 未打包时 create() 拿不到实现，下沉调用报 core_crashed，而不是在模块加载阶段崩溃。
 * 类型全部来自 gen-bindings 生成的 index.d.ts（type-only import，编译后擦除）。
 */
import type {
  FetchTarget, ImportPayload, MihomoClient, MobileCore, UnlockRunner, UnlockSpec as CoreUnlockSpec
} from 'libcore_ohos.so';

export interface CoreBindings {
  /** core-ohos 自身版本（Cargo 包版本）。 */
  version(): string;
  /** dataDir 下打开 / 创建核心数据目录；失败抛 Error（'<变体>: <详情>'）。 */
  openCore(dataDir: string): MobileCore;
  /** mihomo external-controller 的 unix socket 客户端（只连本机控制口；不连就不报错，调用时才报 NotRunning）。 */
  mihomoClient(socketPath: string): MihomoClient;
  redactDiagnostic(text: string): string;
  fetchTarget(url: string): FetchTarget;
  isPublicFetchAddress(ip: string): boolean;
  parseImportPayload(payload: string): ImportPayload;
  /** §26.b 顶层 `overrideScriptSupported()`：core-ohos 带 `script` feature 时 true；旧 .so 没有这个导出 → false。 */
  overrideScriptSupported(): boolean;
  /** §24.b `unlockCatalog()`；.so 不带 unlock feature → undefined。 */
  unlockCatalog(): CoreUnlockSpec[] | undefined;
  /** §24.b 新建一次检测的 UnlockRunner；.so 不带 unlock → undefined。 */
  unlockRunner(): UnlockRunner | undefined;
}

/** UI 与 VPN 扩展进程共用的核心数据目录（同一应用沙箱的 filesDir 下）。 */
export function coreDirOf(filesDir: string): string {
  return filesDir + '/core';
}
