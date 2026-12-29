/*
 * 进程级服务：引擎、设置落盘、VPN 控制器、连接编排、日志模型。EntryAbility 在 onWindowStageCreate 里 install，再 loadContent；
 * 同时把 engine / vpn 放进 AppStorage（ENGINE_KEY / VPN_KEY），供旧式 @StorageProp 页面或调试读取。
 * 页面一律经 AppServices.get() 取用：DevEco 预览器不跑 UIAbility，get() 会退回一个演示用 MockEngine（无 VPN）。
 *
 * 引擎选择：默认 MockEngine；AppStorage[USE_NATIVE_KEY] === true 或启动 Want 参数 zephyr.nativeEngine = true 时
 * 用 NativeEngine（`hdc shell aa start -a EntryAbility -b <bundle> --pb zephyr.nativeEngine true`），创建失败退回 Mock。
 */
import { ZephyrEngine } from '../engine/ZephyrEngine';
import { MockEngine } from '../engine/MockEngine';
import { VpnController, VpnRuntimeHooks } from '../vpn/VpnController';
import { NativeEngine } from '../engine/native/NativeEngine';
import { ConnectionCoordinator } from './ConnectionCoordinator';
import { LogsModel } from './LogsModel';
import { MemoryBackend, SettingsStore } from './SettingsStore';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ToastCenter, ToastEvent } from './ToastCenter';
import { screenReaderOn } from '../common/A11y';
import { AutoUpdateEnv, AutoUpdateTarget, SubscriptionAutoUpdate } from './SubscriptionAutoUpdate';
import { Settings } from '../engine/Model';
import { PerAppLists, PerAppProxy } from './PerAppProxy';
import { bundleManager } from '@kit.AbilityKit';

export const ENGINE_KEY: string = 'zephyr.engine';
export const VPN_KEY: string = 'zephyr.vpn';
/** 调试开关：true = 用 NativeEngine（需打进 libcore_ohos.so）。 */
export const USE_NATIVE_KEY: string = 'zephyr.nativeEngine';

export class AppServices {
  readonly engine: ZephyrEngine;
  readonly vpn: VpnController | undefined;
  readonly connection: ConnectionCoordinator;
  readonly logs: LogsModel;
  /** 页面改设置一律经 settings.update（落盘 + 失败回滚）。 */
  readonly settings: SettingsStore;
  /** 全局吐司 / 撤销（§16.e⑥），根页面的 ZToastHost 显示。 */
  readonly toasts: ToastCenter = new ToastCenter(screenReaderOn);
  /** 订阅后台自动更新（§16.c / §29.c）；只有真实引擎有。 */
  readonly autoUpdate: SubscriptionAutoUpdate | undefined;

  private static instance: AppServices | undefined = undefined;

  private constructor(engine: ZephyrEngine, vpn: VpnController | undefined, settings: SettingsStore) {
    // 真机排查撤销：show / undo / commit(timeout|replaced|dismiss) / undo_missed 都进 hilog（tag ToastCenter）。
    this.toasts.onEvent = (ev: ToastEvent, serial: number, detail: string) => {
      hilog.info(0x5A50, 'ToastCenter', '%{public}s #%{public}d %{public}s', ev, serial, detail);
    };
    this.engine = engine;
    this.settings = settings;
    this.vpn = vpn;
    this.connection = new ConnectionCoordinator(engine, vpn);
    // M3 分应用代理：连接时按当前名单写进启动意图（需重连生效）。
    const self = AppServices.selfBundle();
    this.connection.perAppLists = (): PerAppLists => PerAppProxy.lists(settings.perApp.value, self);
    // 真实引擎：热重载 / 意图改写经 VpnController 的跨进程文件（§16.b③）。
    if (engine instanceof NativeEngine && vpn !== undefined) {
      (engine as NativeEngine).setRuntimeHooks(new VpnRuntimeHooks(vpn));
    }
    this.logs = new LogsModel(engine);
    if (engine instanceof NativeEngine) {
      const env: AutoUpdateEnv = {
        now: (): number => Date.now(),
        onWifi: (): boolean => SubscriptionAutoUpdate.deviceOnWifi(),
        settings: (): Settings => engine.settings().value
      };
      const native = engine as NativeEngine;
      const target: AutoUpdateTarget = { updateDue: (): Promise<string[]> => native.updateDue() };
      this.autoUpdate = new SubscriptionAutoUpdate(target, env);
      this.autoUpdate.start(engine.connectionState());
    } else {
      this.autoUpdate = undefined;
    }
  }

  /** 本 App 的 bundleName（分应用名单里剔除自身）；取不到时空串。 */
  static selfBundle(): string {
    try {
      return bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).name;
    } catch (e) {
      return '';
    }
  }

  static install(engine: ZephyrEngine, vpn: VpnController | undefined, settings: SettingsStore): AppServices {
    if (AppServices.instance !== undefined) {
      AppServices.instance.dispose();
    }
    const s = new AppServices(engine, vpn, settings);
    AppServices.instance = s;
    AppStorage.setOrCreate<ZephyrEngine>(ENGINE_KEY, engine);
    if (vpn !== undefined) {
      AppStorage.setOrCreate<VpnController>(VPN_KEY, vpn);
    }
    return s;
  }

  static get(): AppServices {
    if (AppServices.instance === undefined) {
      // 预览器 / 单测：没有 UIAbility，用演示数据（已连接 2:14:07）。
      const engine = new MockEngine({ demo: true });
      AppServices.instance = new AppServices(engine, undefined, new SettingsStore(engine, new MemoryBackend()));
    }
    return AppServices.instance;
  }

  dispose(): void {
    if (this.engine instanceof NativeEngine) {
      (this.engine as NativeEngine).setRuntimeHooks(undefined);
    }
    if (this.autoUpdate !== undefined) {
      this.autoUpdate.stop();
    }
    this.settings.dispose();
    this.connection.dispose();
    this.logs.stop();
    if (this.vpn !== undefined) {
      this.vpn.dispose();
    }
  }
}
