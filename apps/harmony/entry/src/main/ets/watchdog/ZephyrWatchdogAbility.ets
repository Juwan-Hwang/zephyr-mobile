/*
 * 看门狗（M3 被杀重连，type = workScheduler）：UI 进程被系统回收后，VPN 扩展再被杀就没人看护——
 * 表现为“VPN 关了，切回 App 才恢复”。系统按 WatchdogWork 登记的任务唤醒这里，每拍：
 *   1. 读启动意图 / status.json / reconnect.json，按 ReconnectPolicy.decide 判断；
 *   2. 应该连着却不在且冷却已过 → 记一次尝试，startVpnExtensionAbility（意图不变，扩展 onCreate 照意图启动；
 *      跨进程 IPC，本进程随后被回收也不影响）；
 *   3. 按结果重排下一拍链式任务；不需要再看护（用户已断开 / 按需连接关 / 永久失败）→ 停链。
 * 不加载内核、不写启动意图（意图只由 UI 进程写）。onWorkStart 里只做文件读写与一次 IPC，几毫秒就返回。
 */
import { WorkSchedulerExtensionAbility, workScheduler } from '@kit.BackgroundTasksKit';
import { vpnExtension } from '@kit.NetworkKit';
import { Want } from '@kit.AbilityKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { hilog } from '@kit.PerformanceAnalysisKit';
import { StartIntentStore, VPN_ABILITY_NAME, VpnStatusStore } from '../vpn/StartIntent';
import { ReconnectAction, ReconnectPolicy, ReconnectState, ReconnectStore } from '../vpn/Reconnect';
import { WatchdogWork } from '../vpn/WatchdogWork';

const DOMAIN: number = 0x5A50;
const TAG: string = 'Watchdog';

export default class ZephyrWatchdogAbility extends WorkSchedulerExtensionAbility {
  onWorkStart(work: workScheduler.WorkInfo): void {
    const dir = this.context.filesDir;
    const bundle = this.context.applicationInfo.name;
    const now = Date.now();
    const intent = new StartIntentStore(dir).read();
    const status = new VpnStatusStore(dir).read();
    const store = new ReconnectStore(dir);
    const state = store.read();
    const d = ReconnectPolicy.decide(intent, status, state, now);
    hilog.info(DOMAIN, TAG, 'tick work=%{public}d liveness=%{public}s action=%{public}s failures=%{public}d',
      work.workId, d.liveness, d.action, state.failures);
    if (d.state !== state) {
      this.save(store, d.state);
    }
    if (d.action === ReconnectAction.STOP) {
      WatchdogWork.stopChain(bundle);
      return;
    }
    if (d.action === ReconnectAction.RESTART) {
      this.save(store, ReconnectPolicy.recordAttempt(d.state, now, 'watchdog'));
      const want: Want = { bundleName: bundle, abilityName: VPN_ABILITY_NAME };
      vpnExtension.startVpnExtensionAbility(want).then(() => {
        hilog.info(DOMAIN, TAG, 'vpn extension restarted');
      }).catch((e: BusinessError) => {
        hilog.warn(DOMAIN, TAG, 'restart failed: %{public}d %{public}s', e.code, e.message);
      });
    }
    WatchdogWork.scheduleChain(bundle, ReconnectPolicy.watchdogDelay(d));
  }

  onWorkStop(work: workScheduler.WorkInfo): void {
    hilog.info(DOMAIN, TAG, 'work stop %{public}d', work.workId);
  }

  private save(store: ReconnectStore, s: ReconnectState): void {
    try {
      store.write(s);
    } catch (e) {
      hilog.warn(DOMAIN, TAG, 'reconnect state write failed');
    }
  }
}
