// workScheduler / backgroundTaskManager 运行时替身：记录调用，测试读 globalThis.__bgCalls。
type Call = { fn: string; arg: Object };
const calls: Call[] = [];
(globalThis as Record<string, Object>).__bgCalls = calls;
export const workScheduler = {
  NetworkType: { NETWORK_TYPE_ANY: 0 },
  startWork(w: Object): void { calls.push({ fn: 'startWork', arg: w }); },
  stopWork(w: Object): void { calls.push({ fn: 'stopWork', arg: w }); }
};
export const backgroundTaskManager = {
  async startBackgroundRunning(ctx: Object, modes: Object, agent: Object): Promise<Object> {
    calls.push({ fn: 'startBackgroundRunning', arg: modes }); return { continuousTaskId: 7, notificationId: 9 };
  },
  async updateBackgroundRunning(ctx: Object, modes: Object): Promise<Object> {
    calls.push({ fn: 'updateBackgroundRunning', arg: modes }); return { continuousTaskId: 7, notificationId: 9 };
  },
  async stopBackgroundRunning(ctx: Object, id?: number): Promise<void> { calls.push({ fn: 'stopBackgroundRunning', arg: id ?? -1 }); },
  on(): void {}, off(): void {}
};
export class WorkSchedulerExtensionAbility {}
