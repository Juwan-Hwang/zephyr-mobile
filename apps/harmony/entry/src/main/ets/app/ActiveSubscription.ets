/*
 * 契约 §22.a（对照 Android ui/subs/ActiveSubscription.kt）：生效订阅 = 订阅列表第一个（核心保证：第一个自动生效、
 * 删掉生效订阅回退到下一个），平台不另存 id。订阅页点选某行 → engine.setActiveSubscription；隧道运行中由引擎
 * 随后用新的第一个订阅重写配置并热加载。
 */
import { ErrorCode, Subscription } from '../engine/Model';
import { ZephyrEngine, ZephyrError } from '../engine/ZephyrEngine';

export enum ActivateKind {
  /** 已是生效订阅：不调引擎、不热加载。 */
  UNCHANGED = 'unchanged',
  SWITCHED = 'switched',
  FAILED = 'failed'
}

export interface ActivateOutcome {
  kind: ActivateKind;
  /** SWITCHED：引擎返回的新列表。 */
  subscriptions?: Subscription[];
  /** FAILED：契约错误码；非契约异常为 undefined。 */
  code?: ErrorCode;
}

export class ActiveSubscription {
  static activeId(subs: Subscription[]): string | undefined {
    return subs.length > 0 ? subs[0].id : undefined;
  }

  static async activate(engine: ZephyrEngine, subs: Subscription[], target: Subscription): Promise<ActivateOutcome> {
    if (ActiveSubscription.activeId(subs) === target.id) {
      const o: ActivateOutcome = { kind: ActivateKind.UNCHANGED };
      return o;
    }
    try {
      const list = await engine.setActiveSubscription(target.id);
      const o: ActivateOutcome = { kind: ActivateKind.SWITCHED, subscriptions: list };
      return o;
    } catch (e) {
      const o: ActivateOutcome = { kind: ActivateKind.FAILED, code: e instanceof ZephyrError ? (e as ZephyrError).code : undefined };
      return o;
    }
  }

  /** 一行错误：subscription_not_found 用「先添加一个订阅」，其余「无法切换至 X」（同 Android errorText）。 */
  static errorText(code: ErrorCode | undefined): Resource {
    return code === ErrorCode.SUBSCRIPTION_NOT_FOUND ? $r('app.string.home_failure_no_subscription') : $r('app.string.subs_error_activate');
  }
}
