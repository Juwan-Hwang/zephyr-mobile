import { Want } from './kit.AbilityKit';
import { common, WantAgent } from './kit.AbilityKit';
export namespace workScheduler {
  enum NetworkType { NETWORK_TYPE_ANY = 0 }
  interface WorkInfo {
    workId: number; bundleName: string; abilityName: string; isPersisted?: boolean; networkType?: NetworkType;
    isRepeat?: boolean; repeatCycleTime?: number; earliestStartTime?: number; parameters?: Record<string, number | string | boolean>;
  }
  function startWork(work: WorkInfo): void;
  function stopWork(work: WorkInfo, needCancel?: boolean): void;
}
export class WorkSchedulerExtensionAbility {
  context: { filesDir: string; applicationInfo: { name: string } };
  onWorkStart(work: workScheduler.WorkInfo): void;
  onWorkStop(work: workScheduler.WorkInfo): void;
}
export namespace backgroundTaskManager {
  interface ContinuousTaskNotification { slotType?: number; contentType?: number; notificationId: number; continuousTaskId?: number }
  enum ContinuousTaskCancelReason { USER_CANCEL = 1, SYSTEM_CANCEL = 2, USER_CANCEL_REMOVE_NOTIFICATION = 3 }
  interface ContinuousTaskCancelInfo { reason: ContinuousTaskCancelReason; id: number }
  function startBackgroundRunning(context: common.Context, bgModes: string[], wantAgent: WantAgent): Promise<ContinuousTaskNotification>;
  function updateBackgroundRunning(context: common.Context, bgModes: string[]): Promise<ContinuousTaskNotification>;
  function stopBackgroundRunning(context: common.Context, continuousTaskId?: number): Promise<void>;
  function on(type: 'continuousTaskCancel', callback: (info: ContinuousTaskCancelInfo) => void): void;
  function off(type: 'continuousTaskCancel', callback?: (info: ContinuousTaskCancelInfo) => void): void;
}
