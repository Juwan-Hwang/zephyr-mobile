/*
 * 连接中的长时任务 + 常驻通知（M3，UI 进程）。规则与文案见 OngoingNotice.ets，这里只做系统调用：
 * - 需要时（意图 active，且隧道在跑 / 启动中 / 重连序列里）申请 dataTransfer 长时任务：系统显示常驻通知，UI 进程退到后台
 *   不被冻结（被杀重连的计时器、流量都在这个进程里）；不需要了就停。start / stop 串行，前后台快速切换不会交叠。
 * - 每 REFRESH_MS 用同一 notificationId 重新 publish 通知内容（速率 + 线路 + “断开连接”按钮），每 RENEW_MS 原地续期；
 *   带按钮发布失败时退回不带按钮（系统实况窗样式是否接受按钮：待真机确认）。
 * - 按钮经 WantAgent 拉起 EntryAbility（Want 参数 NOTICE_ACTION_PARAM = disconnect），由 App 断开，算用户手动断开（§16.a⑤）。
 * - 首次申请前若通知未开启，向用户请求一次（同 Android 13 的 POST_NOTIFICATIONS，只问一次，标记落在 filesDir）。
 * 任何失败只记日志：保活是锦上添花，不能影响连接本身。
 */
import { common, wantAgent, WantAgent } from '@kit.AbilityKit';
import { backgroundTaskManager } from '@kit.BackgroundTasksKit';
import { notificationManager } from '@kit.NotificationKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { fileIo } from '@kit.CoreFileKit';
import { ConnectionState, ProxyMode, Scene, TrafficSample } from '../engine/Model';
import { Subscription as StreamSub } from '../engine/Stream';
import { ZephyrEngine } from '../engine/ZephyrEngine';
import { Labels } from '../common/Labels';
import { ZTerm } from '../generated/ZTerms';
import { VpnController, VpnState } from '../vpn/VpnController';
import { VpnPhase } from '../vpn/StartIntent';
import { ReconnectAction } from '../vpn/Reconnect';
import {
  CancelHandling, NOTICE_ACTION_DISCONNECT, NOTICE_ACTION_PARAM, NOTICE_TITLE, NoticeScene, OngoingNotice, RENEW_MS, REFRESH_MS
} from './OngoingNotice';

const DOMAIN: number = 0x5A50;
const TAG: string = 'KeepAlive';
const BG_MODES: string[] = ['dataTransfer'];
const ASKED_FILE: string = 'notice-permission-asked';
/** 系统实况窗进度通知的 typeCode（downloadTemplate，官方 startBackgroundRunning 示例）。 */
const LIVE_VIEW_TYPE_CODE: number = 8;

export class KeepAlive {
  private ctx: common.UIAbilityContext;
  private engine: ZephyrEngine;
  private vpn: VpnController;
  private subs: StreamSub[] = [];
  private chain: Promise<void> = Promise.resolve();
  private on: boolean = false;
  private taskId: number = -1;
  private notificationId: number = -1;
  /** 本次连接里用户划掉了通知：不再申请，直到下一次连接。 */
  private userDismissed: boolean = false;
  private retries: number = 0;
  private refreshTimer: number = -1;
  private renewTimer: number = -1;
  private retryTimer: number = -1;
  private progress: number = 0;
  private down: number = 0;
  private up: number = 0;
  private buttons: boolean = true;
  private openAgent: WantAgent | undefined = undefined;
  private disconnectAgent: WantAgent | undefined = undefined;
  private disposed: boolean = false;
  private listening: boolean = false;

  constructor(ctx: common.UIAbilityContext, engine: ZephyrEngine, vpn: VpnController) {
    this.ctx = ctx;
    this.engine = engine;
    this.vpn = vpn;
  }

  start(): void {
    this.listenCancel();
    this.subs.push(this.engine.traffic().subscribe((t: TrafficSample) => {
      this.down = t.downBps;
      this.up = t.upBps;
    }));
    this.subs.push(this.vpn.state().subscribe((s: VpnState) => this.reconcile(s)));
  }

  dispose(): void {
    this.disposed = true;
    for (const s of this.subs) {
      s.cancel();
    }
    this.subs = [];
    this.clearTimers();
    if (this.listening) {
      try {
        backgroundTaskManager.off('continuousTaskCancel');
      } catch (e) {
        // 忽略。
      }
      this.listening = false;
    }
  }

  /** 状态变化时：该不该有长时任务。 */
  reconcile(s: VpnState): void {
    const active = this.vpn.intentActive();
    if (!active) {
      this.userDismissed = false;
      this.retries = 0;
    }
    let wanted = false;
    if (active && !this.userDismissed) {
      wanted = s.phase === VpnPhase.RUNNING || s.phase === VpnPhase.STARTING ||
        this.vpn.decide(Date.now()).action !== ReconnectAction.STOP;
    }
    if (wanted) {
      this.queue(() => this.doStart());
    } else {
      this.queue(() => this.doStop());
    }
  }

  private queue(op: () => Promise<void>): void {
    this.chain = this.chain.then(op).catch((e: Error) => {
      hilog.warn(DOMAIN, TAG, 'op failed: %{public}s', String(e));
    });
  }

  private async doStart(): Promise<void> {
    if (this.on || this.disposed) {
      return;
    }
    await this.askPermissionOnce();
    const open = await this.agent(0, undefined);
    if (open === undefined || this.disposed) {
      return;
    }
    this.openAgent = open;
    // 每次新申请都先试带按钮（上次失败可能是偶发，CodeAnt #400）。
    this.buttons = true;
    this.disconnectAgent = await this.agent(1, NOTICE_ACTION_DISCONNECT);
    try {
      const n = await backgroundTaskManager.startBackgroundRunning(this.ctx, BG_MODES, open);
      this.on = true;
      this.taskId = n.continuousTaskId !== undefined ? n.continuousTaskId : -1;
      this.notificationId = n.notificationId !== undefined ? n.notificationId : -1;
      hilog.info(DOMAIN, TAG, 'continuous task started id=%{public}d notification=%{public}d', this.taskId, this.notificationId);
    } catch (e) {
      const be = e as BusinessError;
      hilog.warn(DOMAIN, TAG, 'startBackgroundRunning failed: %{public}d %{public}s', be.code, be.message);
      return;
    }
    this.publish();
    this.refreshTimer = setInterval(() => this.publish(), REFRESH_MS);
    this.renewTimer = setInterval(() => this.queue(() => this.renew()), RENEW_MS);
  }

  private async doStop(): Promise<void> {
    this.clearTimers();
    if (!this.on) {
      return;
    }
    this.on = false;
    const id = this.taskId;
    this.taskId = -1;
    this.notificationId = -1;
    try {
      if (id >= 0) {
        await backgroundTaskManager.stopBackgroundRunning(this.ctx, id);
      } else {
        await backgroundTaskManager.stopBackgroundRunning(this.ctx);
      }
      hilog.info(DOMAIN, TAG, 'continuous task stopped');
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'stopBackgroundRunning failed: %{public}d', (e as BusinessError).code);
    }
  }

  private async renew(): Promise<void> {
    if (!this.on) {
      return;
    }
    try {
      const n = await backgroundTaskManager.updateBackgroundRunning(this.ctx, BG_MODES);
      if (n.notificationId !== undefined && n.notificationId > 0) {
        this.notificationId = n.notificationId;
      }
      this.retries = 0;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'renew failed, restart: %{public}d', (e as BusinessError).code);
      await this.doStop();
      await this.doStart();
    }
  }

  /** 刷新通知（同一 notificationId）：内容变了、进度值也变，系统才算“已更新”。 */
  private publish(): void {
    if (!this.on || this.notificationId <= 0) {
      return;
    }
    this.progress = OngoingNotice.nextProgress(this.progress);
    const req = this.request(this.buttons);
    notificationManager.publish(req).catch((e: BusinessError) => {
      hilog.warn(DOMAIN, TAG, 'publish failed: %{public}d %{public}s (buttons %{public}s)', e.code, e.message, String(this.buttons));
      if (this.buttons) {
        this.buttons = false;
        notificationManager.publish(this.request(false)).catch((e2: BusinessError) => {
          hilog.warn(DOMAIN, TAG, 'publish (no buttons) failed: %{public}d', e2.code);
        });
      }
    });
  }

  private request(withButtons: boolean): notificationManager.NotificationRequest {
    const connecting = this.vpn.state().value.phase !== VpnPhase.RUNNING;
    const text = connecting ? this.str($r('app.string.common_status_connecting_ellipsis')) : OngoingNotice.speed(this.down, this.up);
    const route = connecting ? '' : this.route();
    const tpl: notificationManager.NotificationTemplate = {
      name: 'downloadTemplate',
      data: { 'title': NOTICE_TITLE, 'fileName': route.length > 0 ? route : text, 'progressValue': this.progress }
    };
    const req: notificationManager.NotificationRequest = {
      content: {
        notificationContentType: notificationManager.ContentType.NOTIFICATION_CONTENT_SYSTEM_LIVE_VIEW,
        systemLiveView: { typeCode: LIVE_VIEW_TYPE_CODE, title: NOTICE_TITLE, text: text, additionalText: route }
      },
      id: this.notificationId,
      notificationSlotType: notificationManager.SlotType.LIVE_VIEW,
      template: tpl,
      isAlertOnce: true,
      isOngoing: true
    };
    if (this.openAgent !== undefined) {
      req.wantAgent = this.openAgent;
    }
    if (withButtons && this.disconnectAgent !== undefined) {
      const b: notificationManager.NotificationActionButton = { title: this.str(ZTerm.disconnect), wantAgent: this.disconnectAgent };
      req.actionButtons = [b];
    }
    return req;
  }

  private route(): string {
    const c: ConnectionState = this.engine.connectionState().value;
    if (c.mode === ProxyMode.GLOBAL) {
      return this.str($r('app.string.notif_route_global'), this.str($r('app.string.notif_route_global_any')));
    }
    const scenes: NoticeScene[] = this.engine.scenes().value.map((s: Scene): NoticeScene => {
      const n = Labels.sceneName(s);
      const ns: NoticeScene = { name: typeof n === 'string' ? n as string : this.str(n as Resource), node: s.selected.name };
      return ns;
    });
    return OngoingNotice.route(scenes);
  }

  private str(r: Resource, arg?: string): string {
    try {
      return arg === undefined ? this.ctx.resourceManager.getStringSync(r.id) : this.ctx.resourceManager.getStringSync(r.id, arg);
    } catch (e) {
      return '';
    }
  }

  /** 打开 App（action 未给）或带动作参数拉起 EntryAbility。 */
  private async agent(code: number, action: string | undefined): Promise<WantAgent | undefined> {
    const params: Record<string, Object> = {};
    if (action !== undefined) {
      params[NOTICE_ACTION_PARAM] = action;
    }
    const info: wantAgent.WantAgentInfo = {
      wants: [{ bundleName: this.ctx.abilityInfo.bundleName, abilityName: this.ctx.abilityInfo.name, parameters: params }],
      actionType: wantAgent.OperationType.START_ABILITY,
      requestCode: code,
      actionFlags: [wantAgent.WantAgentFlags.UPDATE_PRESENT_FLAG]
    };
    try {
      return await wantAgent.getWantAgent(info);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'getWantAgent failed: %{public}d', (e as BusinessError).code);
      return undefined;
    }
  }

  private listenCancel(): void {
    try {
      backgroundTaskManager.on('continuousTaskCancel', (info: backgroundTaskManager.ContinuousTaskCancelInfo) => {
        if (this.taskId >= 0 && info.id !== this.taskId) {
          return;
        }
        this.on = false;
        this.taskId = -1;
        this.notificationId = -1;
        this.clearTimers();
        const h = OngoingNotice.cancelHandling(info.reason);
        hilog.info(DOMAIN, TAG, 'continuous task cancelled reason=%{public}d → %{public}s', info.reason, h);
        if (h === CancelHandling.GIVE_UP) {
          this.userDismissed = true;
          return;
        }
        this.retries++;
        const wait = OngoingNotice.retryDelay(this.retries);
        if (wait < 0) {
          return;
        }
        this.retryTimer = setTimeout(() => {
          this.retryTimer = -1;
          this.reconcile(this.vpn.state().value);
        }, wait);
      });
      this.listening = true;
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'listen continuousTaskCancel failed');
    }
  }

  private async askPermissionOnce(): Promise<void> {
    const flag = this.ctx.filesDir + '/' + ASKED_FILE;
    try {
      if (fileIo.accessSync(flag) || await notificationManager.isNotificationEnabled()) {
        return;
      }
      const f = fileIo.openSync(flag, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY);
      fileIo.closeSync(f);
      await notificationManager.requestEnableNotification(this.ctx);
    } catch (e) {
      // 用户拒绝 / 不支持：长时任务照常申请，只是通知可能不显示。
      hilog.info(DOMAIN, TAG, 'notification not enabled: %{public}d', (e as BusinessError).code);
    }
  }

  private clearTimers(): void {
    if (this.refreshTimer >= 0) {
      clearInterval(this.refreshTimer);
      this.refreshTimer = -1;
    }
    if (this.renewTimer >= 0) {
      clearInterval(this.renewTimer);
      this.renewTimer = -1;
    }
    if (this.retryTimer >= 0) {
      clearTimeout(this.retryTimer);
      this.retryTimer = -1;
    }
  }
}
