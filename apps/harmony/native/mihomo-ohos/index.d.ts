// libmihomo_ohos.so 的 ArkTS/TS 类型声明（手写；gen-dts.mjs --check 与 src/lib.rs 的 #[napi] 函数逐个核对，
// 并同步到 entry/src/main/cpp/types/libmihomo_ohos/index.d.ts）。用法：import mihomo from 'libmihomo_ohos.so';
// VPN 扩展进程（内核）与 App 进程（zm_url_test 测速、§24 解锁检测的探测监听）都用。libzmihomo.so 由 load() 按需 dlopen；未加载时 stop / running / traffic / memory /
// freeOsMemory 是空操作或零值，其余抛 Error('libzmihomo not loaded: <原因>')。
// 内核错误串（start / reload 的 resolve 值）原样透传，只进日志，UI 按 ErrorCode 本地化。

export interface Traffic {
  upBps: number;
  downBps: number;
  upTotal: number;
  downTotal: number;
}

/** 本模块版本（Cargo 包版本）。 */
export function version(): string;

/** dlopen libzmihomo.so；path 省略 = 按 soname 在应用库命名空间里找。null = 已加载，否则错误串（可换路径再调）。 */
export function load(path?: string | null): string | null;

export function loaded(): boolean;

/** 最近一次 load 失败的原因（成功后为 null）。 */
export function loadError(): string | null;

/** zm_start（async work）。null = 成功，string = 内核错误串。 */
export function start(homeDir: string, configYaml: string, controllerUnix: string): Promise<string | null>;

/** zm_reload（async work）。null = 成功。 */
export function reload(configYaml: string): Promise<string | null>;

/** zm_url_test（async work），返回 JSON（mihomo-mobile/urltest.go）。 */
export function urlTest(proxiesJson: string, url: string, timeoutMs: number, concurrency: number): Promise<string>;

/** zm_stop：同步，返回时内核已停（不关 tun fd）。 */
export function stop(): void;

export function running(): boolean;

export function traffic(): Traffic;

/** zm_memory：mihomo 自报字节数。 */
export function memory(): number;

export function setMemoryLimit(bytes: number): void;

export function freeOsMemory(): void;

/** zm_logs，返回 JSON（mihomo-mobile/logs.go）。 */
export function logs(since: number, minLevel: string, limit: number): string;

/** zm_set_geodata_timeout（毫秒）：<0 恢复默认 15000，0 = 只用本地文件。 */
export function setGeodataTimeout(ms: number): void;

/** zm_version，例如 "mihomo v1.19.35"。 */
export function mihomoVersion(): string;

/** 已加载的 libzmihomo 带 §24.c 的 zm_probe_listener_open / close。 */
export function probeSupported(): boolean;

/** zm_probe_listener_open（契约 §24.c）：成功 JSON {"id","port","user","pass"}，失败 {"error":"..."}。 */
export function probeListenerOpen(proxyJson: string, idleMs: number): string;

/** zm_probe_listener_close：true = 已关闭，false = 不存在 / 未加载。 */
export function probeListenerClose(id: string): boolean;

/**
 * zm_set_socket_hook：mihomo 每建一个出站 socket 都在 ArkTS 主线程上调 hook(fd, network)；返回 true（或 resolve true）放行，
 * false / 抛错 / 拒绝 / 非布尔 / 超过 timeoutMs（默认 5000）一律拒连（fail-closed）。null 卸载。回调里不得 close fd。
 */
export function setSocketHook(hook: ((fd: number, network: string) => boolean | Promise<boolean>) | null, timeoutMs?: number): void;
