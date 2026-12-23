/*
 * 动效参数（同 Android ZAnim / 原型 CSS 变量）：
 * - micro 120 ms / standard 200 ms 用 EaseOut cubic-bezier(0.2, 0.8, 0.2, 1)；
 * - slow 320 ms 用 Spring cubic-bezier(0.16, 1, 0.3, 1)（弹层滑入、卡片展开）；
 * - inOut cubic-bezier(0.4, 0, 0.2, 1)。
 * 用法：.animation(ZAnim.standard()) / TransitionEffect.OPACITY.animation(ZAnim.standard())。
 */
import { curves } from '@kit.ArkUI';

export class ZAnim {
  static readonly MICRO: number = 120;
  static readonly STANDARD: number = 200;
  static readonly SLOW: number = 320;

  static easeOut(): ICurve {
    return curves.cubicBezierCurve(0.2, 0.8, 0.2, 1);
  }

  static easeInOut(): ICurve {
    return curves.cubicBezierCurve(0.4, 0, 0.2, 1);
  }

  static spring(): ICurve {
    return curves.cubicBezierCurve(0.16, 1, 0.3, 1);
  }

  static micro(): AnimateParam {
    return { duration: ZAnim.MICRO, curve: ZAnim.easeOut() };
  }

  static standard(): AnimateParam {
    return { duration: ZAnim.STANDARD, curve: ZAnim.easeOut() };
  }

  static slow(): AnimateParam {
    return { duration: ZAnim.SLOW, curve: ZAnim.spring() };
  }

  /** 进场分段动画（漏斗、轨迹）：保留各自时长与错峰，曲线统一 EaseOut。 */
  static staged(duration: number, delay: number): AnimateParam {
    return { duration: duration, delay: delay, curve: ZAnim.easeOut() };
  }
}
