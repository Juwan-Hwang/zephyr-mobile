/*
 * 主 UIAbility：选引擎、读回落盘的设置（SettingsStore.restore）、建 VpnController、装进 AppServices（同时放进 AppStorage），再加载 pages/Index。
 * 外链（zephyr:// clash:// clashmeta:// mihomo://）解析成导入请求交给 ImportInbox（同时写 AppStorage IMPORT_REQUEST_KEY），
 * 页面据此出确认面板（§16.e⑦，从不自动导入）。冷启动走 onCreate，已在前台 / 后台时（launchType = singleton）走 onNewWant。
 *
 * 引擎：默认 MockEngine；USE_NATIVE_KEY（AppStorage）或 Want 参数 zephyr.nativeEngine = true 时用 NativeEngine，
 * 创建失败（缺 .so 等）退回 Mock 并记日志。引擎是异步建的，所以 loadContent 放在 install 之后。
 */
import { AbilityConstant, bundleManager, Configuration, ConfigurationConstant, UIAbility, Want } from '@kit.AbilityKit';
import { deviceInfo } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { window } from '@kit.ArkUI';
import { AppServices, USE_NATIVE_KEY } from '../app/AppServices';
import { ImportInbox } from '../app/ImportInbox';
import { ZTheme } from '../common/Theme';
import { Appearance, Settings } from '../engine/Model';
import { Subscription as StreamSub } from '../engine/Stream';
import { PreferencesBackend } from '../app/PreferencesBackend';
import { KeyValueBackend, MemoryBackend, SettingsStore } from '../app/SettingsStore';
import { MockEngine } from '../engine/MockEngine';
import { NativeEngine } from '../engine/native/NativeEngine';
import { ZephyrEngine } from '../engine/ZephyrEngine';
import { VpnController } from '../vpn/VpnController';
import { DeepLinks } from './DeepLink';
import { CARD_ACTION_PARAM } from '../widget/CardSnapshot';
import { CardSync } from '../widget/CardSync';
import { KeepAlive } from '../app/KeepAlive';
import { NOTICE_ACTION_DISCONNECT, NOTICE_ACTION_PARAM } from '../app/OngoingNotice';

const DOMAIN: number = 0x5A50;
const TAG: string = 'EntryAbility';

export default class EntryAbility extends UIAbility {
  private wantsNative: boolean = false;
  /** 服务卡片快照发布（§17.c）。 */
  private cardSync: CardSync | undefined = undefined;
  /** 冷启动时卡片电源按钮的请求：页面加载完（Index 已订阅导入事件）再执行。 */
  private pendingCardToggle: boolean = false;
  /** M3 常驻通知 / 长时任务（连接期间）。 */
  private keepAlive: KeepAlive | undefined = undefined;
  /** 冷启动时通知上的“断开连接”：页面加载完再执行。 */
  private pendingNoticeDisconnect: boolean = false;
  private contentReady: boolean = false;
  private themeSub: StreamSub | undefined = undefined;
  private appliedAppearance: Appearance | undefined = undefined;

  onCreate(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    const p = want.parameters;
    const fromWant = p !== undefined && p[USE_NATIVE_KEY] === true;
    this.wantsNative = fromWant || AppStorage.get<boolean>(USE_NATIVE_KEY) === true;
    this.handleWant(want);
  }

  onNewWant(want: Want, launchParam: AbilityConstant.LaunchParam): void {
    this.handleWant(want);
  }

  onWindowStageCreate(windowStage: window.WindowStage): void {
    this.createEngine().then(async (engine: ZephyrEngine) => {
      const settings = new SettingsStore(engine, await this.openBackend());
      await settings.restore();
      this.followTheme(engine);
      let vpn: VpnController | undefined = undefined;
      try {
        vpn = new VpnController(this.context);
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'VpnController init failed: %{public}s', String(e));
      }
      AppServices.install(engine, vpn, settings);
      this.cardSync = new CardSync(this.context, engine, vpn);
      this.cardSync.start();
      if (vpn !== undefined) {
        this.keepAlive = new KeepAlive(this.context, engine, vpn);
        this.keepAlive.start();
      }
      hilog.info(DOMAIN, TAG, 'engine=%{public}s vpn=%{public}s', engine.kind, String(vpn !== undefined));
      windowStage.loadContent('pages/Index', (err) => {
        if (err && err.code) {
          hilog.error(DOMAIN, TAG, 'loadContent failed: %{public}d %{public}s', err.code, err.message);
          return;
        }
        this.contentReady = true;
        if (this.pendingNoticeDisconnect) {
          this.pendingNoticeDisconnect = false;
          this.noticeDisconnect();
        }
        if (this.pendingCardToggle) {
          this.pendingCardToggle = false;
          // 等 Index 的 aboutToAppear 订阅好 importRequests（没有订阅时开关改为打开导入，§16.b②）。
          setTimeout(() => this.cardToggle(), 300);
        }
      });
    });
  }

  onForeground(): void {
    // 扩展在另一个进程：回前台时读一次 status.json（期间可能被系统停掉）。
    const svc = AppServices.get();
    const vpn = svc.vpn;
    if (vpn !== undefined) {
      vpn.syncFromStatus();
      // M3 被杀重连：后台期间扩展没了而意图仍 active → 按冷却重拉（看门狗没赶上时）。
      svc.connection.checkReconnect();
    }
    // §16.f 订阅自动更新：回前台检查一次到期的（节流 15 分钟，§29.c 按需重载）。
    if (svc.autoUpdate !== undefined) {
      svc.autoUpdate.trigger();
    }
  }

  onConfigurationUpdate(config: Configuration): void {
    ZTheme.shared().isDark = config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
  }

  onDestroy(): void {
    if (this.keepAlive !== undefined) {
      this.keepAlive.dispose();
      this.keepAlive = undefined;
    }
    if (this.cardSync !== undefined) {
      this.cardSync.dispose();
      this.cardSync = undefined;
    }
    if (this.themeSub !== undefined) {
      this.themeSub.cancel();
      this.themeSub = undefined;
    }
    AppServices.get().dispose();
  }

  /** §16.c accent / appearance 立即生效：深浅色交给系统（资源色自动跟随），强调色进 ZTheme。 */
  private followTheme(engine: ZephyrEngine): void {
    const theme = ZTheme.shared();
    theme.isDark = this.context.config.colorMode === ConfigurationConstant.ColorMode.COLOR_MODE_DARK;
    this.themeSub = engine.settings().subscribe((s: Settings) => {
      theme.accent = s.accent;
      if (s.appearance !== this.appliedAppearance) {
        this.appliedAppearance = s.appearance;
        const mode = s.appearance === Appearance.DARK ? ConfigurationConstant.ColorMode.COLOR_MODE_DARK
          : s.appearance === Appearance.LIGHT ? ConfigurationConstant.ColorMode.COLOR_MODE_LIGHT
          : ConfigurationConstant.ColorMode.COLOR_MODE_NOT_SET;
        try {
          this.context.getApplicationContext().setColorMode(mode);
        } catch (e) {
          hilog.error(DOMAIN, TAG, 'setColorMode failed: %{public}s', String(e));
        }
      }
    });
  }

  private async openBackend(): Promise<KeyValueBackend> {
    try {
      return await PreferencesBackend.open(this.context);
    } catch (e) {
      // 拿不到 preferences 时本次运行只在内存里保存，改动不会丢在半路（下次启动回到上次成功落盘的值）。
      hilog.error(DOMAIN, TAG, 'preferences unavailable: %{public}s', String(e));
      return new MemoryBackend();
    }
  }

  private async createEngine(): Promise<ZephyrEngine> {
    if (this.wantsNative) {
      try {
        const n = await NativeEngine.create(this.context.filesDir);
        n.setClientInfo(this.appVersion(), this.osVersion());
        return n;
      } catch (e) {
        hilog.error(DOMAIN, TAG, 'NativeEngine unavailable, falling back to mock: %{public}s', String(e));
      }
    }
    return new MockEngine();
  }

  /** 订阅拉取 UA（§17.d）：App 版本。 */
  private appVersion(): string | undefined {
    try {
      return bundleManager.getBundleInfoForSelfSync(bundleManager.BundleFlag.GET_BUNDLE_INFO_DEFAULT).versionName;
    } catch (e) {
      return undefined;
    }
  }

  /** 订阅拉取 UA（§17.d）：HarmonyOS 版本（发行版版本号，如 5.0.0）。 */
  private osVersion(): string | undefined {
    try {
      const v = deviceInfo.distributionOSVersion;
      return v !== undefined && v.length > 0 ? v : deviceInfo.osFullName;
    } catch (e) {
      return undefined;
    }
  }

  /** 服务卡片电源按钮（postCardAction router，契约 §17.e③）：用户在卡片上的操作，断开算手动断开（§16.a⑤）。 */
  private cardToggle(): void {
    const svc = AppServices.get();
    svc.connection.toggle().catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'card toggle failed: %{public}s', String(e));
    });
  }

  /** 常驻通知上的“断开连接”（M3）：算用户手动断开，暂停按需连接（§16.a⑤）。 */
  private noticeDisconnect(): void {
    AppServices.get().connection.disconnect().catch((e: Error) => {
      hilog.error(DOMAIN, TAG, 'notice disconnect failed: %{public}s', String(e));
    });
  }

  private handleWant(want: Want): void {
    const p = want.parameters;
    if (p !== undefined && p[NOTICE_ACTION_PARAM] === NOTICE_ACTION_DISCONNECT) {
      hilog.info(DOMAIN, TAG, 'notice disconnect');
      if (this.contentReady) {
        this.noticeDisconnect();
      } else {
        this.pendingNoticeDisconnect = true;
      }
      return;
    }
    if (p !== undefined && p[CARD_ACTION_PARAM] === 'toggle') {
      hilog.info(DOMAIN, TAG, 'card toggle');
      if (this.contentReady) {
        this.cardToggle();
      } else {
        this.pendingCardToggle = true;
      }
      return;
    }
    const req = DeepLinks.parse(want.uri, Date.now());
    if (req === undefined) {
      return;
    }
    // URI 可能带订阅 token：日志只记 scheme 和结果。
    hilog.info(DOMAIN, TAG, 'import link: %{public}s ok=%{public}s', req.scheme, String(req.payload !== undefined));
    ImportInbox.post(req);
  }
}
