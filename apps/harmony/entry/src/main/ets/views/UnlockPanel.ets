/*
 * 契约 §24 解锁检测：节点详情里的面板（对照 Android ui/nodes/UnlockPanel）。
 * - 检测属于弹层：关闭弹层 / 换节点（本组件销毁）即停止，停止的检测不保存（UnlockRunner 最坏约 96 MB，§24.b）。
 * - 结论用状态文字 + 颜色（不只靠颜色，§18）；basis 为 officialList / inferred 标「推断」；ruleStale 弱化并提示「规则可能已过期」；
 *   提示语（noteKey）与证据放在可展开的详情里。
 * - 入口（copy-3.0 §24，A #402，对照 iOS UnlockPanel.actionRow）：标题 unlock_entry_title，副标题未检测 / 已检测写
 *   unlock_entry_count（目录服务数）；未连接时「检测」置灰、副标题 unlock_needs_connection；有待定结果时卡片下脚注 unlock_pending_note。
 */
import { hilog } from '@kit.PerformanceAnalysisKit';
import { LengthMetrics } from '@kit.ArkUI';
import { AppServices } from '../app/AppServices';
import { ZTheme } from '../common/Theme';
import {
  ConnectionState, ConnectionStatus, NodeId, UnlockCategory, UnlockEvidence, UnlockReason, UnlockResult, UnlockRow, Unlocks,
  UnlockSpec, UnlockTicket, UnlockVerdict
} from '../engine/Model';
import { Subscription as StreamSub } from '../engine/Stream';
import { ZephyrError } from '../engine/ZephyrEngine';
import { UNLOCK_LOGOS, UnlockLogo } from '../generated/UnlockLogos';

const DOMAIN: number = 0x0000;
const TAG: string = 'ZephyrUnlock';
const CATEGORIES: UnlockCategory[] = [UnlockCategory.AI, UnlockCategory.STREAMING];

/** 回退图标的底色：hue（0–360）→ #RRGGBB，饱和 / 明度固定（浅深色都读得清）。 */
function hueColor(h: number, dark: boolean): string {
  const sat = 0.55;
  // 底上是白字（对比度 ≥ 4.5）：浅深色同一明度，黄绿区间更暗；深色模式不抬明度。
  const light = (h >= 40 && h < 200) ? 0.28 : 0.38;
  const c = (1 - Math.abs(2 * light - 1)) * sat;
  const x = c * (1 - Math.abs(((h / 60) % 2) - 1));
  const m = light - c / 2;
  let r = 0;
  let g = 0;
  let b = 0;
  if (h < 60) { r = c; g = x; } else if (h < 120) { r = x; g = c; } else if (h < 180) { g = c; b = x; }
  else if (h < 240) { g = x; b = c; } else if (h < 300) { r = x; b = c; } else { r = c; b = x; }
  const hex = (v: number): string => Math.round((v + m) * 255).toString(16).padStart(2, '0');
  return '#' + hex(r) + hex(g) + hex(b);
}

export const UNLOCK_ACTION_ID: string = 'zephyr.nodes.unlock.action';

export enum UnlockPhase {
  IDLE = 'idle',
  RUNNING = 'running',
  FAILED = 'failed'
}

function verdictText(v: UnlockVerdict): Resource {
  switch (v) {
    case UnlockVerdict.AVAILABLE:
      return $r('app.string.unlock_available');
    case UnlockVerdict.RESTRICTED:
      return $r('app.string.unlock_restricted');
    case UnlockVerdict.PARTIAL:
      return $r('app.string.unlock_partial');
    default:
      return $r('app.string.unlock_undetermined');
  }
}

function verdictColor(v: UnlockVerdict): Resource {
  switch (v) {
    case UnlockVerdict.AVAILABLE:
      return $r('app.color.screen_green_text');
    case UnlockVerdict.RESTRICTED:
      return $r('app.color.screen_red_text');
    case UnlockVerdict.PARTIAL:
      return $r('app.color.screen_amber_text');
    default:
      return $r('app.color.screen_t3');
  }
}

function reasonText(r: UnlockReason): Resource {
  switch (r) {
    case UnlockReason.ORIGINALS:
      return $r('app.string.unlock_reason_originals');
    case UnlockReason.TIMEOUT:
      return $r('app.string.unlock_reason_timeout');
    case UnlockReason.BLOCKED:
      return $r('app.string.unlock_reason_blocked');
    default:
      return $r('app.string.unlock_reason_network');
  }
}

/** §24.a noteKey → 桌面 unlockNote_<键> 的同名译文；未知键（更新的核心）不显示。 */
function noteText(key: string): Resource | undefined {
  switch (key) {
    case 'codex_inherits_api':
      return $r('app.string.unlock_note_codex_inherits_api');
    case 'ios_datacenter':
      return $r('app.string.unlock_note_ios_datacenter');
    case 'api_outside_list_ban':
      return $r('app.string.unlock_note_api_outside_list_ban');
    case 'api_outside_list':
      return $r('app.string.unlock_note_api_outside_list');
    case 'claude_code_install':
      return $r('app.string.unlock_note_claude_code_install');
    case 'gemini_google_country':
      return $r('app.string.unlock_note_gemini_google_country');
    case 'gemini_api_no_key':
      return $r('app.string.unlock_note_gemini_api_no_key');
    case 'antigravity_account':
      return $r('app.string.unlock_note_antigravity_account');
    case 'github_trade':
      return $r('app.string.unlock_note_github_trade');
    case 'xai_refusal':
      return $r('app.string.unlock_note_xai_refusal');
    case 'grok_inferred':
      return $r('app.string.unlock_note_grok_inferred');
    case 'cursor_vendors':
      return $r('app.string.unlock_note_cursor_vendors');
    case 'tiktok_store':
      return $r('app.string.unlock_note_tiktok_store');
    default:
      return undefined;
  }
}

@ComponentV2
export struct UnlockPanel {
  @Param @Require nodeId: NodeId;

  @Local catalog: UnlockSpec[] = [];
  @Local results: UnlockResult[] = [];
  @Local phase: UnlockPhase = UnlockPhase.IDLE;
  @Local open: string[] = [];
  @Local theme: ZTheme = ZTheme.shared();
  @Local failedLogos: string[] = [];
  @Local connected: boolean = false;

  private ticket: UnlockTicket | undefined = undefined;
  private connSub: StreamSub | undefined = undefined;

  aboutToAppear(): void {
    const engine = AppServices.get().engine;
    const id = this.nodeId;
    this.connSub = engine.connectionState().subscribe((c: ConnectionState) => {
      this.connected = c.status === ConnectionStatus.CONNECTED;
    });
    engine.unlockCatalog().then((c: UnlockSpec[]) => {
      this.catalog = c;
    }).catch(() => {});
    engine.unlockResults(id).then((r: UnlockResult[]) => {
      if (this.phase !== UnlockPhase.RUNNING) {
        this.results = r;
      }
    }).catch(() => {});
  }

  aboutToDisappear(): void {
    if (this.connSub !== undefined) {
      this.connSub.cancel();
      this.connSub = undefined;
    }
    this.stop();
  }

  private run(): void {
    if (!Unlocks.canRun(this.connected, this.running())) {
      return;
    }
    const t = new UnlockTicket();
    this.ticket = t;
    this.phase = UnlockPhase.RUNNING;
    this.open = [];
    AppServices.get().engine.runUnlock(this.nodeId, [], t).then((r: UnlockResult[]) => {
      if (this.ticket === t) {
        this.results = r;
        this.phase = UnlockPhase.IDLE;
        this.ticket = undefined;
      }
    }).catch((e: Object) => {
      if (this.ticket === t) {
        hilog.warn(DOMAIN, TAG, 'unlock check failed: %{public}s', ZephyrError.from(e).message);
        this.phase = UnlockPhase.FAILED;
        this.ticket = undefined;
      }
    });
  }

  private stop(): void {
    const t = this.ticket;
    this.ticket = undefined;
    if (t !== undefined) {
      t.cancel();
    }
    if (this.phase === UnlockPhase.RUNNING) {
      this.phase = UnlockPhase.IDLE;
    }
  }

  private running(): boolean {
    return this.phase === UnlockPhase.RUNNING;
  }

  private actionText(): Resource {
    if (this.running()) {
      return $r('app.string.unlock_stop');
    }
    return this.results.length === 0 ? $r('app.string.unlock_run') : $r('app.string.unlock_rerun');
  }

  /** 入口副标题：检测中 / 未连接 / 失败 / 服务数（同 iOS actionRow 的 subtitle；未检测也写服务数，同桌面 unlockEntryIdleHint）。 */
  private subtitle(): Resource {
    if (this.running()) {
      return $r('app.string.unlock_running');
    }
    if (!this.connected) {
      return $r('app.string.unlock_needs_connection');
    }
    if (this.phase === UnlockPhase.FAILED) {
      return $r('app.string.unlock_failed');
    }
    if (this.catalog.length === 0) {
      return $r('app.string.unlock_none');
    }
    return $r('app.plural.unlock_entry_count', this.catalog.length, this.catalog.length);
  }

  private subtitleColor(): Resource {
    return !this.running() && this.connected && this.phase === UnlockPhase.FAILED
      ? $r('app.color.screen_red_text') : $r('app.color.screen_t3');
  }

  private rowsOf(cat: UnlockCategory): UnlockRow[] {
    return Unlocks.rows(this.catalog, this.results).filter((r: UnlockRow) => r.category === cat);
  }

  private detailsLabel(open: boolean): string {
    try {
      return this.getUIContext().getHostContext()!.resourceManager.getStringSync(
        (open ? $r('app.string.unlock_hide_details') : $r('app.string.unlock_show_details')).id);
    } catch (e) {
      return '';
    }
  }

  private expandable(row: UnlockRow): boolean {
    return Unlocks.expandable(row.result, this.running());
  }

  private toggle(id: string): void {
    this.open = this.open.indexOf(id) >= 0 ? this.open.filter((x: string) => x !== id) : this.open.concat([id]);
  }

  /** 官方 Logo（copy-3.0 §24，fit：bare 不加底板；加载失败或无 SVG 时回退 mark 字母 + hue）。装饰性，名称已在旁边。 */
  @Builder
  logoView(id: string, name: string) {
    if (UNLOCK_LOGOS.has(id)) {
      this.logoBody(UNLOCK_LOGOS.get(id)!, this.failedLogos.indexOf(id) >= 0, id)
    }
  }

  @Builder
  logoBody(logo: UnlockLogo, failed: boolean, id: string) {
    if (logo.fit === 'mark' || failed) {
      Text(logo.mark)
        .fontSize(logo.mark.length > 2 ? 9 : 12)
        .fontWeight(FontWeight.Medium)
        .fontColor(Color.White)
        .maxLines(1)
        .textAlign(TextAlign.Center)
        .width(28)
        .height(28)
        .borderRadius(7)
        .backgroundColor(hueColor(logo.hue, this.theme.isDark))
        .accessibilityLevel('no')
    } else {
      Image($rawfile('unlock-logos/' + (this.theme.isDark ? logo.dark : logo.light)))
        .width(logo.fit === 'wide' ? 40 : 28)
        .height(28)
        .objectFit(ImageFit.Contain)
        .padding(logo.fit === 'padded' ? 4 : (logo.fit === 'bare' ? 0 : 2))
        .borderRadius(7)
        .backgroundColor(logo.fit === 'bare' ? Color.Transparent : $r('app.color.screen_s2'))
        .accessibilityLevel('no')
        .onError(() => {
          if (this.failedLogos.indexOf(id) < 0) {
            this.failedLogos = this.failedLogos.concat([id]);
          }
        })
    }
  }

  @Builder
  rowView(row: UnlockRow) {
    Column({ space: 2 }) {
      Row({ space: 12 }) {
        this.logoView(row.id, row.name)
        Text(row.name)
          .fontSize(16)
          .fontColor($r('app.color.screen_t1'))
          .maxLines(2)
          .layoutWeight(1)
        if (this.running()) {
          Text('…').fontSize(16).fontColor($r('app.color.screen_t3'))
        } else if (row.result === undefined) {
          Text('—').fontSize(16).fontColor($r('app.color.screen_t4'))
        } else {
          Row() {
            Text(verdictText(row.result.verdict))
              .fontSize(16)
              .fontColor(verdictColor(row.result.verdict))
            if (row.result.region !== undefined) {
              Text(' · ' + row.result.region)
                .fontSize(16)
                .fontColor(verdictColor(row.result.verdict))
            }
          }
        }
      }
      .width('100%')
      if (row.result !== undefined && !this.running()) {
        this.subline(row.result)
        if (this.open.indexOf(row.id) >= 0 && Unlocks.hasDetails(row.result)) {
          this.details(row.result)
        }
      }
    }
    .width('100%')
    .constraintSize({ minHeight: 52 })
    .justifyContent(FlexAlign.Center)
    .alignItems(HorizontalAlign.Start)
    .padding({ left: 20, right: 20, top: 12, bottom: 12 })
    .opacity(this.running() || (row.result !== undefined && row.result.ruleStale) ? 0.55 : 1)
    .accessibilityGroup(true)
    .accessibilityRole(this.expandable(row) ? AccessibilityRoleType.BUTTON : AccessibilityRoleType.TEXT)
    .accessibilityDescription(this.expandable(row)
      ? this.detailsLabel(this.open.indexOf(row.id) >= 0) : '')
    .onClick(() => {
      if (this.expandable(row)) {
        this.toggle(row.id);
      }
    })
  }

  /** 原因短标签 ·「推断」·「规则可能已过期」。 */
  @Builder
  subline(r: UnlockResult) {
    if (Unlocks.reason(r) !== undefined || Unlocks.inferred(r) || r.ruleStale) {
      Row() {
        if (Unlocks.reason(r) !== undefined) {
          Text(reasonText(Unlocks.reason(r)!)).fontSize(13).fontColor($r('app.color.screen_t3'))
        }
        if (Unlocks.inferred(r)) {
          if (Unlocks.reason(r) !== undefined) {
            Text(' · ').fontSize(13).fontColor($r('app.color.screen_t3'))
          }
          Text($r('app.string.unlock_inferred')).fontSize(13).fontColor($r('app.color.screen_t3'))
        }
        if (r.ruleStale) {
          if (Unlocks.reason(r) !== undefined || Unlocks.inferred(r)) {
            Text(' · ').fontSize(13).fontColor($r('app.color.screen_t3'))
          }
          Text($r('app.string.unlock_rule_stale')).fontSize(13).fontColor($r('app.color.screen_t3'))
        }
      }
    }
  }

  @Builder
  details(r: UnlockResult) {
    Column({ space: 4 }) {
      if (r.noteKey !== undefined && noteText(r.noteKey) !== undefined) {
        Text(noteText(r.noteKey)!)
          .fontSize(13)
          .fontColor($r('app.color.screen_t2'))
          .margin({ bottom: 2 })
      }
      if (r.reason !== undefined && Unlocks.reason(r) === undefined) {
        Text(r.reason)
          .fontSize(12)
          .fontFamily('monospace')
          .fontColor($r('app.color.screen_t3'))
          .direction(Direction.Ltr)
      }
      ForEach(r.evidence, (e: UnlockEvidence) => {
        Text(e.request + ' → ' + e.observed)
          .fontSize(12)
          .fontFamily('monospace')
          .fontColor($r('app.color.screen_t3'))
          .direction(Direction.Ltr)
      }, (e: UnlockEvidence, i: number) => String(i))
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
    .margin({ top: 8 })
  }

  @Builder
  group(cat: UnlockCategory) {
    if (this.rowsOf(cat).length > 0) {
      Text(cat === UnlockCategory.AI ? $r('app.string.unlock_group_ai') : $r('app.string.unlock_group_streaming'))
        .fontSize(12)
        .fontColor($r('app.color.screen_t3'))
        .padding({ left: 22, right: 22, top: 6, bottom: 6 })
      Column() {
        ForEach(this.rowsOf(cat), (row: UnlockRow, i: number) => {
          if (i > 0) {
            Divider().strokeWidth(1).color($r('app.color.screen_hl')).margin({ start: LengthMetrics.vp(16) })
          }
          this.rowView(row)
        }, (row: UnlockRow) => row.id + ':' + String(row.result !== undefined ? row.result.verdict : '') + ':' +
          String(this.running()) + ':' + String(this.open.indexOf(row.id) >= 0) + ':' +
          String(this.failedLogos.indexOf(row.id) >= 0) + ':' + String(this.theme.isDark))
      }
      .borderRadius(12)
      .backgroundColor($r('app.color.screen_s2'))
      .margin({ left: 16, right: 16, bottom: 8 })
    }
  }

  build() {
    Column() {
      Text($r('app.string.unlock_title'))
        .fontSize(12)
        .fontColor($r('app.color.screen_t3'))
        .padding({ left: 22, right: 22, top: 6, bottom: 6 })
      Row({ space: 8 }) {
        Column({ space: 2 }) {
          Text($r('app.string.unlock_entry_title'))
            .fontSize(16)
            .fontColor($r('app.color.screen_t1'))
            .maxLines(2)
          Text(this.subtitle())
            .fontSize(13)
            .fontColor(this.subtitleColor())
        }
        .layoutWeight(1)
        .alignItems(HorizontalAlign.Start)
        Text(this.actionText())
          .id(UNLOCK_ACTION_ID)
          .fontSize(16)
          .fontColor(this.running() || this.connected ? this.theme.accentColor() : $r('app.color.screen_t3'))
          .constraintSize({ minHeight: 48 })
          .padding({ left: 12, right: 12, top: 14, bottom: 14 })
          .accessibilityRole(AccessibilityRoleType.BUTTON)
          .enabled(this.running() || this.connected)
          .onClick(() => {
            if (this.running()) {
              this.stop();
            } else {
              this.run();
            }
          })
      }
      .width('100%')
      .constraintSize({ minHeight: 64 })
      .padding({ start: LengthMetrics.vp(20), end: LengthMetrics.vp(8), top: 8, bottom: 8 })
      .borderRadius(12)
      .backgroundColor($r('app.color.screen_s2'))
      .margin({ left: 16, right: 16, bottom: 8 })
      ForEach(CATEGORIES, (cat: UnlockCategory) => {
        this.group(cat)
      }, (cat: UnlockCategory) => cat)
      // 脚注（同 iOS：卡片下方）：待定不说明地区。
      if (!this.running() && Unlocks.hasPending(this.results)) {
        Text($r('app.string.unlock_pending_note'))
          .fontSize(13)
          .fontColor($r('app.color.screen_t3'))
          .padding({ left: 22, right: 22, top: 4, bottom: 8 })
      }
    }
    .width('100%')
    .alignItems(HorizontalAlign.Start)
  }
}
