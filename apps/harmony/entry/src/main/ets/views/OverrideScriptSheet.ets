/*
 * 契约 §26：单个订阅的覆写脚本（对照 Android ui/subs/OverrideScriptSheet）。等宽编辑器；保存 = setOverrideScript（空 = 清除）。
 * 脚本失败什么都不改：弹层留着原文，说明是哪类错误（override_invalid 的类别在这里本地化，引擎原文只进日志）。
 * 最近一次更新跳过了脚本（overrideScriptStatus.ok = false）时，弹层先用红色卡片说明，并列出脚本最近的 warn / error 行。
 * §26.g「先试运行再保存」：「试运行」对订阅的原始正文跑 testOverrideScript（什么都不存），显示通过（节点数、耗时、节点 / 规则
 * 增减）或失败（类别）、被恢复的键与脚本日志；保存 = 空白直接清除，否则先试运行、通过才 setOverrideScript。编辑即清掉上次结果。
 * 代码在任何语言（含 RTL）下都从左到右排。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { AppServices } from '../app/AppServices';
import { Format } from '../common/Format';
import { ZTheme } from '../common/Theme';
import { ZBtn } from '../common/ZButtonMods';
import {
  EditorEpoch, OverrideSaveFailure, OverrideScriptErrorKind, OverrideScriptLog, OverrideScriptRun, OverrideScripts, OverrideTestFailure,
  Subscription, SubscriptionDiff
} from '../engine/Model';
import { ZephyrError } from '../engine/ZephyrEngine';

const DOMAIN: number = 0x0000;
const TAG: string = 'ZephyrScript';

export const SCRIPT_EDITOR_ID: string = 'subs_script_editor';
export const SCRIPT_SAVE_ID: string = 'subs_script_save';
export const SCRIPT_CLEAR_ID: string = 'subs_script_clear';
export const SCRIPT_TEST_ID: string = 'subs_script_test';
export const SCRIPT_TEST_CARD_ID: string = 'subs_script_test_card';

/** §26.a 类别 → 文案（同 Android kindText）。 */
export function scriptKindText(k: OverrideScriptErrorKind): Resource {
  switch (k) {
    case OverrideScriptErrorKind.SYNTAX:
      return $r('app.string.subs_script_err_syntax');
    case OverrideScriptErrorKind.RUNTIME:
      return $r('app.string.subs_script_err_runtime');
    case OverrideScriptErrorKind.TIMEOUT:
      return $r('app.string.subs_script_err_timeout');
    case OverrideScriptErrorKind.MEMORY:
      return $r('app.string.subs_script_err_memory');
    case OverrideScriptErrorKind.BAD_RETURN:
      return $r('app.string.subs_script_err_bad_return');
    case OverrideScriptErrorKind.REJECTED:
      return $r('app.string.subs_script_err_rejected');
    case OverrideScriptErrorKind.TOO_LARGE:
      return $r('app.string.subs_script_err_too_large');
    case OverrideScriptErrorKind.INVALID_OUTPUT:
      return $r('app.string.subs_script_err_invalid_output');
    default:
      return $r('app.string.subs_script_err_unsupported');
  }
}

@ComponentV2
export struct OverrideScriptSheet {
  /** 打开时的订阅（弹层关闭动画期间保留上一个由父组件负责）。 */
  @Param sub: Subscription | undefined = undefined;
  /** 最近一次物化的执行记录（undefined = 没有脚本）。 */
  @Param status: OverrideScriptRun | undefined = undefined;
  @Event onDismiss: () => void = () => {};
  /** 保存 / 清除成功：父组件提示并刷新状态。 */
  @Event onChanged: (cleared: boolean) => void = (cleared: boolean) => {};

  @Local text: string = '';
  @Local original: string = '';
  @Local loaded: boolean = false;
  @Local busy: boolean = false;
  @Local error: string = '';
  /** §26.g：编辑器当前文本最近一次的试运行结果；编辑即清掉。 */
  @Local tested: OverrideScriptRun | undefined = undefined;
  @Local theme: ZTheme = ZTheme.shared();
  /** 取消 / 弹层消失时作废进行中的试运行，免得它通过后还去保存（§26.g）。 */
  private epoch: EditorEpoch = new EditorEpoch();

  aboutToAppear(): void {
    this.load();
  }

  aboutToDisappear(): void {
    this.epoch.cancel();
  }

  /** 取消：作废进行中的试运行 → 保存，再关闭。已经发给核心的 setOverrideScript 不可撤回（核心失败什么都不改）。 */
  private cancel(): void {
    this.epoch.cancel();
    this.busy = false;
    this.onDismiss();
  }

  private load(): void {
    const s = this.sub;
    if (s === undefined) {
      return;
    }
    this.loaded = false;
    this.error = '';
    this.tested = undefined;
    AppServices.get().engine.overrideScript(s.id).then((src: string | undefined) => {
      this.text = src ?? '';
      this.original = src ?? '';
      this.loaded = true;
    }).catch(() => {
      this.text = '';
      this.original = '';
      this.loaded = true;
    });
  }

  private str(r: Resource): string {
    try {
      return this.getUIContext().getHostContext()!.resourceManager.getStringSync(r.id);
    } catch (e) {
      return '';
    }
  }

  private errorText(e: Object): string {
    const z = ZephyrError.from(e);
    switch (OverrideScripts.saveFailure(z.code, z.message)) {
      case OverrideSaveFailure.KIND: {
        const kind = this.str(scriptKindText(OverrideScripts.kindFromMessage(z.message)!));
        try {
          return this.getUIContext().getHostContext()!.resourceManager
            .getStringSync($r('app.string.subs_script_save_failed_reason').id, kind);
        } catch (err) {
          return kind;
        }
      }
      case OverrideSaveFailure.RELOAD:
        return this.str($r('app.string.local_proxy_apply_failed'));
      default:
        return this.str($r('app.string.hm_script_save_error'));
    }
  }

  private fmt(r: Resource, ...args: string[]): string {
    try {
      return this.getUIContext().getHostContext()!.resourceManager.getStringSync(r.id, ...args);
    } catch (e) {
      return '';
    }
  }

  /** 试运行没能开始（同 Android testErrorText）。 */
  private testErrorText(e: Object): string {
    const z = ZephyrError.from(e);
    switch (OverrideScripts.testFailure(z.code, z.message)) {
      case OverrideTestFailure.NO_SAMPLE:
        return this.str($r('app.string.subs_script_test_no_sample'));
      case OverrideTestFailure.KIND:
        return this.fmt($r('app.string.subs_script_test_failed'),
          this.str(scriptKindText(OverrideScripts.kindFromMessage(z.message)!)));
      default:
        return this.str($r('app.string.subs_script_save_failed'));
    }
  }

  /** 试运行卡片标题：通过 · N 个节点 · 耗时，或「试运行失败：类别」。 */
  private testHead(run: OverrideScriptRun): string {
    if (!run.ok) {
      return this.fmt($r('app.string.subs_script_test_failed'), this.str(scriptKindText(OverrideScripts.testKind(run))));
    }
    let nodes = '';
    try {
      nodes = this.getUIContext().getHostContext()!.resourceManager.getIntPluralStringValueSync(
        $r('app.plural.common_node_count').id, run.nodeCount, Format.grouped(run.nodeCount));
    } catch (e) {
      nodes = Format.grouped(run.nodeCount);
    }
    return this.str($r('app.string.subs_script_test_ok')) + ' · ' + nodes + ' · ' + this.fmt($r('app.string.subs_script_test_duration'), run.durationMs.toString());
  }

  /**
   * §26.b / §26.g：对原始正文试运行，什么都不存。then 只在通过时跑（保存继续 setOverrideScript）。
   */
  private test(then?: () => void, orElse?: (e: ZephyrError) => boolean): void {
    const s = this.sub;
    if (s === undefined || this.busy) {
      return;
    }
    this.busy = true;
    this.error = '';
    const source = this.text;
    const ticket = this.epoch.begin();
    AppServices.get().engine.testOverrideScript(s.id, source).then((run: OverrideScriptRun) => {
      if (!this.epoch.isCurrent(ticket)) {
        return; // 已取消：结果与保存都作废
      }
      this.busy = false;
      this.tested = run;
      if (run.ok && then !== undefined) {
        then();
      }
    }).catch((e: Object) => {
      const z = ZephyrError.from(e);
      hilog.warn(DOMAIN, TAG, 'testOverrideScript failed: %{public}s', z.message);
      if (!this.epoch.isCurrent(ticket)) {
        return;
      }
      this.busy = false;
      this.tested = undefined;
      if (orElse !== undefined && orElse(z)) {
        return;
      }
      this.error = this.testErrorText(e);
    });
  }

  /** 保存：空白直接清除；其余先试运行，通过才保存（同 Android onAction）。 */
  private onSave(): void {
    const source = this.text;
    if (OverrideScripts.saveNeedsTest(source)) {
      // 本地配置没有样本：不能预览，直接保存（核心对已装正文执行，失败什么都不改）
      this.test(() => this.save(source), (z: ZephyrError): boolean => {
        if (!OverrideScripts.saveWithoutTest(z.code, z.message)) {
          return false;
        }
        this.save(source);
        return true;
      });
    } else {
      this.save('');
    }
  }

  private dirty(): boolean {
    return this.loaded && this.text !== this.original;
  }

  private save(source: string): void {
    const s = this.sub;
    if (s === undefined || this.busy) {
      return;
    }
    this.busy = true;
    this.error = '';
    const ticket = this.epoch.begin();
    AppServices.get().engine.setOverrideScript(s.id, source).then(() => {
      this.original = source;
      this.busy = false;
      this.onChanged(OverrideScripts.normalized(source) === undefined);
      if (this.epoch.isCurrent(ticket)) {
        this.onDismiss();
      }
    }).catch((e: Object) => {
      hilog.warn(DOMAIN, TAG, 'setOverrideScript failed: %{public}s', ZephyrError.from(e).message);
      if (!this.epoch.isCurrent(ticket)) {
        return;
      }
      this.error = this.errorText(e);
      this.busy = false;
    });
  }

  @Builder
  header() {
    Row() {
      Text($r('app.string.common_cancel'))
        .fontSize(16)
        .fontColor($r('app.color.screen_t2'))
        .constraintSize({ minWidth: 48, minHeight: 48 })
        .padding(12)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .onClick(() => this.cancel())
      Text($r('app.string.subs_script_title'))
        .fontSize(17)
        .fontWeight(FontWeight.Medium)
        .fontColor($r('app.color.screen_t1'))
        .textAlign(TextAlign.Center)
        .maxLines(1)
        .layoutWeight(1)
      Text($r('app.string.subs_script_save'))
        .id(SCRIPT_SAVE_ID)
        .fontSize(16)
        .fontWeight(FontWeight.Medium)
        .fontColor(this.dirty() && !this.busy ? this.theme.accentColor() : $r('app.color.screen_t4'))
        .constraintSize({ minWidth: 48, minHeight: 48 })
        .padding(12)
        .textAlign(TextAlign.Center)
        .accessibilityRole(AccessibilityRoleType.BUTTON)
        .enabled(this.dirty() && !this.busy)
        .onClick(() => this.onSave())
    }
    .width('100%')
    .padding({ left: 10, right: 10, top: 4, bottom: 4 })
  }

  /** §26.b：最近一次更新跳过了脚本（其余照常更新）：类别 + 脚本自己最近的 warn / error 行。 */
  @Builder
  skippedCard(st: OverrideScriptRun) {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Circle().width(7).height(7).fill($r('app.color.screen_red'))
        Text($r('app.string.subs_script_skipped'))
          .fontSize(16)
          .fontColor($r('app.color.screen_red_text'))
      }
      if (st.error !== undefined) {
        Text(scriptKindText(st.error))
          .fontSize(13)
          .fontColor($r('app.color.screen_t2'))
      }
      if (OverrideScripts.problemLines(st).length > 0) {
        Text($r('app.string.hm_script_log_heading'))
          .fontSize(13)
          .fontColor($r('app.color.screen_t3'))
          .margin({ top: 4 })
        ForEach(OverrideScripts.problemLines(st), (l: OverrideScriptLog) => {
          Text(l.message)
            .fontSize(12)
            .fontFamily('monospace')
            .fontColor($r('app.color.screen_t2'))
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .direction(Direction.Ltr)
        }, (l: OverrideScriptLog, i: number) => String(i))
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(14)
    .borderRadius(16)
    .backgroundColor($r('app.color.screen_red_a'))
  }

  /** §26.g：一次试运行——通过（节点数、耗时）或失败（类别）、节点 / 规则增减、被恢复的键、脚本日志。 */
  @Builder
  testCard(run: OverrideScriptRun) {
    Column({ space: 4 }) {
      Row({ space: 8 }) {
        Circle().width(7).height(7).fill(run.ok ? $r('app.color.screen_green') : $r('app.color.screen_red'))
        Text(this.testHead(run))
          .fontSize(16)
          .fontColor(run.ok ? $r('app.color.screen_t1') : $r('app.color.screen_red_text'))
          .layoutWeight(1)
      }
      if (OverrideScripts.testDiff(run) !== undefined) {
        Text(this.diffText(OverrideScripts.testDiff(run)!))
          .fontSize(13)
          .fontColor($r('app.color.screen_t2'))
      }
      if (run.ignoredKeys.length > 0) {
        Text(this.fmt($r('app.string.subs_script_test_ignored'), run.ignoredKeys.join(', ')))
          .fontSize(13)
          .fontColor($r('app.color.screen_t2'))
      }
      if (OverrideScripts.testLines(run).length > 0) {
        Text($r('app.string.subs_script_test_logs'))
          .fontSize(13)
          .fontColor($r('app.color.screen_t3'))
          .margin({ top: 4 })
        ForEach(OverrideScripts.testLines(run), (l: OverrideScriptLog) => {
          Text('[' + l.level + '] ' + l.message)
            .fontSize(12)
            .fontFamily('monospace')
            .fontColor(OverrideScripts.isProblem(l) ? $r('app.color.screen_red_text') : $r('app.color.screen_t2'))
            .maxLines(3)
            .textOverflow({ overflow: TextOverflow.Ellipsis })
            .direction(Direction.Ltr)
        }, (l: OverrideScriptLog, i: number) => String(i))
      }
    }
    .id(SCRIPT_TEST_CARD_ID)
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .padding(14)
    .borderRadius(16)
    .backgroundColor(run.ok ? $r('app.color.screen_green_a') : $r('app.color.screen_red_a'))
  }

  private diffText(d: SubscriptionDiff): string {
    return this.fmt($r('app.string.subs_script_test_diff'), d.addedNodes.toString(), d.removedNodes.toString(),
      d.ruleChanges.toString());
  }

  build() {
    Column({ space: 0 }) {
      this.header()
      Scroll() {
        Column({ space: 10 }) {
          if (this.sub !== undefined) {
            Text(this.sub.name)
              .fontSize(13)
              .fontColor($r('app.color.screen_t3'))
              .maxLines(1)
              .textOverflow({ overflow: TextOverflow.Ellipsis })
              .padding({ left: 6, right: 6 })
          }
          if (this.status !== undefined && !this.status.ok) {
            this.skippedCard(this.status)
          }
          TextArea({ text: this.text, placeholder: OverrideScripts.PLACEHOLDER })
            .id(SCRIPT_EDITOR_ID)
            .fontFamily('monospace')
            .fontSize(13)
            .fontColor($r('app.color.screen_t1'))
            .placeholderColor($r('app.color.screen_t3'))
            .placeholderFont({ size: 13, family: 'monospace' })
            .caretColor(this.theme.accentColor())
            .backgroundColor($r('app.color.screen_s2'))
            .borderRadius(16)
            .padding(14)
            .constraintSize({ minHeight: 240 })
            .width('100%')
            .direction(Direction.Ltr)
            .enableAutoFill(false)
            .enabled(this.loaded && !this.busy)
            .accessibilityText($r('app.string.subs_script_title'))
            .onChange((v: string) => {
              this.text = v;
              this.error = '';
              this.tested = undefined;
            })
          if (this.error.length > 0) {
            Text(this.error)
              .fontSize(13)
              .fontColor($r('app.color.screen_red_text'))
              .padding({ left: 6, right: 6 })
          }
          if (this.tested !== undefined) {
            this.testCard(this.tested)
          }
          Text($r('app.string.subs_script_hint'))
            .fontSize(13)
            .fontColor($r('app.color.screen_t3'))
            .padding({ left: 6, right: 6 })
          Button($r('app.string.subs_script_test'))
            .id(SCRIPT_TEST_ID)
            .attributeModifier(ZBtn.secondary())
            .width('100%')
            .enabled(this.loaded && !this.busy && this.text.trim().length > 0)
            .onClick(() => this.test())
          if (this.original.length > 0) {
            Button($r('app.string.subs_script_clear'))
              .id(SCRIPT_CLEAR_ID)
              .attributeModifier(ZBtn.danger())
              .width('100%')
              .enabled(!this.busy)
              .onClick(() => this.save(''))
          }
        }
        .width('100%')
        .alignItems(HorizontalAlign.Start)
        .padding({ left: 16, right: 16, top: 4, bottom: 24 })
      }
      .layoutWeight(1)
      .scrollBar(BarState.Off)
      .align(Alignment.Top)
    }
    .width('100%')
    .height('100%')
  }
}
