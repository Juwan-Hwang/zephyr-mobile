import { LengthMetrics } from '@kit.ArkUI';
import { antifraudPicker } from '@kit.DeviceSecurityKit';
import { common } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { ZBtn } from '../common/ZButtonMods';
/*
 * 设置 › 分应用代理（M3，鸿蒙平台扩展；逻辑与契约位置见 app/PerAppProxy.ets）：
 * 模式（关闭 / 仅所选应用走代理 / 所选应用不走代理）、应用名单（每行“删除”）、添加（系统应用选择器 + 手动输入包名）。
 * 写进 UI 进程 preferences（SettingsStore.updatePerApp），连接时进启动意图；已连接时改动提示“重新连接后生效”（需重连，同 tun 设置）。
 * 系统应用选择器 antifraudPicker.selectFraudApp 需要受限权限 ohos.permission.USE_FRAUD_APP_PICKER（ACL）；本构建未声明，
 * 调用返回 201 / 设备不支持时隐藏该入口并提示改用手动输入。普通应用拿不到已安装应用列表（getAllBundleInfo 是系统接口）。
 */
import { AppServices } from '../app/AppServices';
import {
  PER_APP_MODES, PerAppAddResult, PerAppConfig, PerAppEntry, PerAppMode, PerAppProxy
} from '../app/PerAppProxy';
import { ZSection } from '../components/ZSection';
import { ZChoiceRow } from '../components/ZChoiceRow';
import { ConnectionState, ConnectionStatus } from '../engine/Model';
import { Subscription as StreamSub } from '../engine/Stream';
import { ZTheme } from '../common/Theme';
import { ZTerm } from '../generated/ZTerms';

export const PER_APP_INPUT_ID: string = 'zephyr.perApp.input';
export const PER_APP_ADD_ID: string = 'zephyr.perApp.add';
export const PER_APP_PICK_ID: string = 'zephyr.perApp.pick';
const PICK_MAX: number = 50;
const SYSCAP_ANTIFRAUD: string = 'SystemCapability.Security.Antifraud';

@ComponentV2
export struct PerAppPage {
  @Local mode: PerAppMode = PerAppMode.OFF;
  @Local apps: PerAppEntry[] = [];
  @Local input: string = '';
  @Local connected: boolean = false;
  /** 本页改过名单 / 模式且已连接：提示重连。 */
  @Local dirty: boolean = false;
  @Local pickerOk: boolean = canIUse(SYSCAP_ANTIFRAUD);
  @Local theme: ZTheme = ZTheme.shared();
  private subs: StreamSub[] = [];
  private self: string = AppServices.selfBundle();

  aboutToAppear(): void {
    const svc = AppServices.get();
    this.subs.push(svc.settings.perApp.subscribe((c: PerAppConfig) => {
      this.mode = c.mode;
      this.apps = c.apps.slice();
    }));
    this.subs.push(svc.engine.connectionState().subscribe((c: ConnectionState) => {
      const now = c.status === ConnectionStatus.CONNECTED || c.status === ConnectionStatus.CONNECTING;
      if (now && !this.connected) {
        // 新连接按已保存的名单建：之前的“重新连接后生效”不再适用（CodeAnt #400）。
        this.dirty = false;
      }
      this.connected = now;
    }));
  }

  aboutToDisappear(): void {
    for (const s of this.subs) {
      s.cancel();
    }
    this.subs = [];
  }

  private current(): PerAppConfig {
    return AppServices.get().settings.perApp.value;
  }

  private toast(r: Resource): void {
    this.getUIContext().getPromptAction().showToast({ message: r });
  }

  private write(next: PerAppConfig): void {
    const before = this.current();
    AppServices.get().settings.updatePerApp(next).then(() => {
      if (PerAppProxy.differs(before, next, this.self)) {
        this.dirty = true;
      }
    }).catch(() => {
      this.toast($r('app.string.settings_save_failed'));
      this.mode = before.mode;
      this.apps = before.apps.slice();
    });
  }

  private addResult(): PerAppAddResult {
    return PerAppProxy.check(this.current(), this.input, this.self);
  }

  private add(): void {
    const r = this.addResult();
    if (r !== PerAppAddResult.OK) {
      this.toast(this.reason(r));
      return;
    }
    const next = PerAppProxy.add(this.current(), this.input, '', this.self);
    if (next !== undefined) {
      this.input = '';
      this.write(next);
    }
  }

  private reason(r: PerAppAddResult): Resource {
    switch (r) {
      case PerAppAddResult.DUPLICATE:
        return $r('app.string.hm_per_app_duplicate');
      case PerAppAddResult.SELF:
        return $r('app.string.hm_per_app_self');
      case PerAppAddResult.FULL:
        return $r('app.string.hm_per_app_full');
      default:
        return $r('app.string.hm_per_app_invalid');
    }
  }

  private pick(): void {
    const ctx = this.getUIContext().getHostContext() as common.UIAbilityContext;
    antifraudPicker.selectFraudApp(ctx, { maxSelectNumber: PICK_MAX }).then((res: antifraudPicker.AntifraudAppResult) => {
      const picked: PerAppEntry[] = (res.appInfo ?? []).map((a: antifraudPicker.SingleAntifraudAppInfo): PerAppEntry => {
        const e: PerAppEntry = { bundle: a.bundleName, label: a.label !== undefined && a.label.length > 0 ? a.label : a.applicationName };
        return e;
      });
      if (picked.length > 0) {
        this.write(PerAppProxy.merge(this.current(), picked, this.self));
      }
    }).catch((e: BusinessError) => {
      hilog.warn(0x5A50, 'PerApp', 'app picker failed: %{public}d', e.code);
      this.pickerOk = false;
      this.toast($r('app.string.hm_per_app_pick_unavailable'));
    });
  }

  private modeLabel(m: PerAppMode): Resource {
    return m === PerAppMode.ALLOW ? $r('app.string.hm_per_app_allow')
      : m === PerAppMode.DENY ? $r('app.string.hm_per_app_deny') : $r('app.string.hm_per_app_off');
  }

  private footer(): Resource {
    if (this.dirty && this.connected) {
      return $r('app.string.hm_per_app_reconnect');
    }
    if (this.mode === PerAppMode.ALLOW && this.apps.length === 0) {
      return $r('app.string.hm_per_app_allow_empty');
    }
    return $r('app.string.hm_per_app_footer');
  }

  build() {
    NavDestination() {
      Scroll() {
        Column({ space: 20 }) {
          ZSection({ footer: this.footer() }) {
            ZChoiceRow({
              title: $r('app.string.hm_per_app_mode'),
              options: PER_APP_MODES.map((m: PerAppMode): ResourceStr => this.modeLabel(m)),
              selected: Math.max(0, PER_APP_MODES.indexOf(this.mode)),
              divider: false,
              onSelect: (i: number) => {
                const m = PER_APP_MODES[i];
                if (m !== undefined && m !== this.mode) {
                  this.mode = m;
                  this.write(PerAppProxy.withMode(this.current(), m));
                }
              }
            })
          }
          ZSection({ header: $r('app.string.hm_per_app_apps') }) {
            ForEach(this.apps, (e: PerAppEntry) => {
              Column() {
                Row() {
                  Column({ space: 2 }) {
                    Text(e.label.length > 0 ? e.label : e.bundle)
                      .fontSize(16)
                      .fontColor($r('app.color.screen_t1'))
                      .maxLines(1)
                      .textOverflow({ overflow: TextOverflow.Ellipsis })
                    if (e.label.length > 0) {
                      Text(e.bundle)
                        .fontSize(12)
                        .fontColor($r('app.color.screen_t2'))
                        .maxLines(1)
                        .textOverflow({ overflow: TextOverflow.Ellipsis })
                    }
                  }
                  .alignItems(HorizontalAlign.Start)
                  .layoutWeight(1)
                  Button(ZTerm.delete)
                    .attributeModifier(ZBtn.danger())
                    .onClick(() => this.write(PerAppProxy.remove(this.current(), e.bundle)))
                }
                .width('100%')
                .constraintSize({ minHeight: 52 })
                .padding({ start: LengthMetrics.vp(16), end: LengthMetrics.vp(8), top: 6, bottom: 6 })
                Divider().strokeWidth(1).color($r('app.color.screen_hl')).margin({ start: LengthMetrics.vp(16) })
              }
            }, (e: PerAppEntry) => e.bundle + '|' + e.label)
            if (this.pickerOk) {
              Row() {
                Button($r('app.string.hm_per_app_pick'))
                  .attributeModifier(ZBtn.ghost(this.theme.accentColor()))
                  .id(PER_APP_PICK_ID)
                  .onClick(() => this.pick())
              }
              .width('100%')
              .padding({ start: LengthMetrics.vp(4), end: LengthMetrics.vp(8) })
            }
            Row() {
              TextInput({ text: this.input, placeholder: $r('app.string.hm_per_app_add_hint') })
                .id(PER_APP_INPUT_ID)
                .layoutWeight(1)
                .height(44)
                .fontSize(16)
                .backgroundColor(Color.Transparent)
                .fontColor($r('app.color.screen_t1'))
                .enterKeyType(EnterKeyType.Done)
                .onChange((v: string) => {
                  this.input = v;
                })
                .onSubmit(() => this.add())
              Button($r('app.string.common_add'))
                .attributeModifier(ZBtn.ghost(this.theme.accentColor()))
                .id(PER_APP_ADD_ID)
                .enabled(this.input.trim().length > 0)
                .onClick(() => this.add())
            }
            .width('100%')
            .padding({ start: LengthMetrics.vp(4), end: LengthMetrics.vp(8) })
          }
        }
        .width('100%')
        .padding({ left: 16, right: 16, top: 8, bottom: 32 })
      }
      .width('100%')
      .height('100%')
      .align(Alignment.Top)
      .scrollBar(BarState.Off)
    }
    .title($r('app.string.hm_per_app_title'))
    .backgroundColor($r('app.color.screen_bg'))
  }
}
