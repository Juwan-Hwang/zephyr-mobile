/*
 * 连接中常驻通知（M3；契约 §17.c “常驻通知：待 D 确认”；对照 Android vpn/Notifications.ongoing）的纯逻辑：
 * 文案拼装、长时任务被取消时怎么办、刷新节奏。系统调用都在 KeepAlive.ets。
 *
 * 鸿蒙做法（官方 FAQ“应用切换到后台后 VPN 功能保活”+ 参考实现 HarmonyOS-sing-box 1.1.4 F34-4）：
 * - 连接期间 UI 进程申请 dataTransfer 长时任务（backgroundTaskManager.startBackgroundRunning），系统据此显示常驻通知，
 *   App 退到后台也不被冻结（被杀重连、流量显示都靠它）；
 * - 系统要求至少每 10 分钟更新一次该通知，否则以“未更新进度”撤销任务（回调 reason 仍可能报 USER_CANCEL）：
 *   每 REFRESH_MS 用同一 notificationId 重新 publish（实况窗 downloadTemplate，内容 = 速率 + 线路），每 RENEW_MS 原地续期；
 * - 只有 USER_CANCEL_REMOVE_NOTIFICATION（用户划掉通知）算用户不要了，本次连接不再申请；其余取消按 15 s 冷却重申请，
 *   连续 RETRY_MAX 次后放弃到下次连接。
 * 文案同 Android：标题 “Zephyr”，正文 “2.8 MB/s ↓ · 194 KB/s ↑”，第二行线路（规则模式 = 各场景及其节点，全局 = 全局 · 节点）。
 * 鸿蒙实况窗（Live View Kit，iOS 实时活动的对应物）按 §17.c 不做；这里的系统实况窗样式只是长时任务通知的载体。
 */
import { Format } from '../common/Format';

export const NOTICE_TITLE: string = 'Zephyr';
/** 通知内容刷新（≤ 10 分钟系统上限，取 1 分钟让速率不至于太旧）。 */
export const REFRESH_MS: number = 60000;
/** 长时任务原地续期。 */
export const RENEW_MS: number = 300000;
/** 被系统撤销后的重申请冷却与次数。 */
export const RETRY_DELAY_MS: number = 15000;
export const RETRY_MAX: number = 3;
/** 刷新时进度值循环区间（downloadTemplate 需要变化的进度，系统才认作“有更新”）。 */
export const PROGRESS_MIN: number = 1;
export const PROGRESS_MAX: number = 99;
/** 通知按钮 / 点击带给 EntryAbility 的 Want 参数名与值。 */
export const NOTICE_ACTION_PARAM: string = 'zephyrNotice';
export const NOTICE_ACTION_DISCONNECT: string = 'disconnect';

/** backgroundTaskManager.ContinuousTaskCancelReason 的取值（SDK 枚举，免得纯逻辑依赖 Kit）。 */
export const CANCEL_USER: number = 1;
export const CANCEL_SYSTEM: number = 2;
export const CANCEL_USER_REMOVE_NOTIFICATION: number = 3;

export enum CancelHandling {
  /** 用户划掉通知：本次连接不再申请。 */
  GIVE_UP = 'give_up',
  /** 系统撤销（含误报成 USER_CANCEL 的“未更新进度”）：冷却后重申请。 */
  RETRY = 'retry'
}

export interface NoticeScene {
  /** 已本地化的场景名。 */
  name: string;
  node: string;
}

export class OngoingNotice {
  /** "2.8 MB/s ↓ · 194 KB/s ↑"（同 Android）。 */
  static speed(downBps: number, upBps: number): string {
    return Format.rateText(Math.max(0, downBps)) + ' ↓ · ' + Format.rateText(Math.max(0, upBps)) + ' ↑';
  }

  /** 规则模式：“AI 东京 03 · 视频 香港 HKT”；没有场景时空串。 */
  static route(scenes: NoticeScene[]): string {
    const parts: string[] = [];
    for (const s of scenes) {
      if (s.name.length > 0) {
        parts.push(s.node.length > 0 ? s.name + ' ' + s.node : s.name);
      }
    }
    return parts.join(' · ');
  }

  /** 下一次刷新带的进度值：在 [PROGRESS_MIN, PROGRESS_MAX] 里循环。 */
  static nextProgress(prev: number): number {
    return prev >= PROGRESS_MAX || prev < PROGRESS_MIN ? PROGRESS_MIN : prev + 1;
  }

  static cancelHandling(reason: number): CancelHandling {
    return reason === CANCEL_USER_REMOVE_NOTIFICATION ? CancelHandling.GIVE_UP : CancelHandling.RETRY;
  }

  /** 第 attempt 次（从 1 起）重申请前的等待；超过 RETRY_MAX → -1（放弃）。 */
  static retryDelay(attempt: number): number {
    return attempt >= 1 && attempt <= RETRY_MAX ? RETRY_DELAY_MS : -1;
  }
}
