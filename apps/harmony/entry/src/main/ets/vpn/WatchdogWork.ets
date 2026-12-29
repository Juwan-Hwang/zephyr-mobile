/*
 * 看门狗延迟任务的注册 / 注销（M3 被杀重连），只在 UI 进程引用（VpnController）。
 * 看门狗本体是 watchdog/ZephyrWatchdogAbility（type = workScheduler）：UI 进程被回收后，系统按任务唤醒它检查隧道，
 * 应该连着却不在时重拉 VPN 扩展（决定见 Reconnect.ets）。两种任务，同参考实现 HarmonyOS-sing-box 1.1.4：
 * - 循环任务（系统要求间隔 ≥ 2 小时，isPersisted：重启后保留）：兜底；
 * - 链式一次性任务：每拍结束由看门狗按状态重排下一拍（健康 10 分钟，刚重拉 2 分钟）。
 *   earliestStartTime 是**相对**请求时刻的延迟毫秒数，不是时间戳（F34-1：传 Date.now()+x 会排到几十年后）。
 * 注册 / 注销都只记日志：看门狗是兜底，失败不能影响连接本身。startWork 与 stopWork 用同一份 WorkInfo 构造（系统会校验字段）。
 */
import { workScheduler } from '@kit.BackgroundTasksKit';
import { hilog } from '@kit.PerformanceAnalysisKit';

const DOMAIN: number = 0x5A50;
const TAG: string = 'Watchdog';

/** module.json5 extensionAbilities 里的 name。 */
export const WATCHDOG_ABILITY_NAME: string = 'ZephyrWatchdogAbility';
export const WATCHDOG_REPEAT_ID: number = 5201;
export const WATCHDOG_CHAIN_ID: number = 5202;
/** 循环任务间隔：系统下限 2 小时。 */
export const WATCHDOG_REPEAT_MS: number = 2 * 60 * 60 * 1000;
/** 注册时就播种的第一拍（链式任务）。 */
export const WATCHDOG_SEED_MS: number = 10 * 60 * 1000;

export class WatchdogWork {
  static repeatInfo(bundleName: string): workScheduler.WorkInfo {
    const w: workScheduler.WorkInfo = {
      workId: WATCHDOG_REPEAT_ID,
      bundleName: bundleName,
      abilityName: WATCHDOG_ABILITY_NAME,
      isPersisted: true,
      networkType: workScheduler.NetworkType.NETWORK_TYPE_ANY,
      isRepeat: true,
      repeatCycleTime: WATCHDOG_REPEAT_MS
    };
    return w;
  }

  /** delayMs：相对延迟（见文件头）。 */
  static chainInfo(bundleName: string, delayMs: number): workScheduler.WorkInfo {
    const w: workScheduler.WorkInfo = {
      workId: WATCHDOG_CHAIN_ID,
      bundleName: bundleName,
      abilityName: WATCHDOG_ABILITY_NAME,
      isPersisted: true,
      networkType: workScheduler.NetworkType.NETWORK_TYPE_ANY,
      isRepeat: false,
      earliestStartTime: Math.max(0, Math.floor(delayMs))
    };
    return w;
  }

  /** 用户连接时（幂等）：先清旧任务再登记，否则同 id 重复 startWork 报 9700004。 */
  static register(bundleName: string): void {
    const repeat = WatchdogWork.repeatInfo(bundleName);
    WatchdogWork.quietStop(repeat);
    try {
      workScheduler.startWork(repeat);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'register repeat failed: %{public}s', JSON.stringify(e));
    }
    WatchdogWork.scheduleChain(bundleName, WATCHDOG_SEED_MS);
  }

  /** 重排链式任务（看门狗每拍结束、UI 注册时）。 */
  static scheduleChain(bundleName: string, delayMs: number): void {
    WatchdogWork.quietStop(WatchdogWork.chainInfo(bundleName, 0));
    try {
      workScheduler.startWork(WatchdogWork.chainInfo(bundleName, delayMs));
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'schedule chain failed: %{public}s', JSON.stringify(e));
    }
  }

  /** 用户手动断开：两种任务都停（停不掉也无妨，看门狗醒来看到意图 inactive 会自行停链）。 */
  static unregister(bundleName: string): void {
    WatchdogWork.quietStop(WatchdogWork.repeatInfo(bundleName));
    WatchdogWork.quietStop(WatchdogWork.chainInfo(bundleName, 0));
  }

  static stopChain(bundleName: string): void {
    WatchdogWork.quietStop(WatchdogWork.chainInfo(bundleName, 0));
  }

  private static quietStop(w: workScheduler.WorkInfo): void {
    try {
      workScheduler.stopWork(w, true);
    } catch (e) {
      // 没登记过：正常。
    }
  }
}
