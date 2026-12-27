/*
 * 契约 §22.b（U27 修订）：首页折叠的「错误详情」只显示经 redactDiagnostic 处理过的原文。
 * 核心 core-mobile 有顶层 redactDiagnostic，但 core-ohos 还没导出，所以 MockEngine 与 NativeEngine 都用这里的
 * fallbackRedact（对照 Android core-engine Diagnostics.fallbackRedact，形状相同）：折叠空白；每个 http:// / https://
 * URL 只留 scheme + host（凭据、路径、query、token 都去掉）；超过 240 字截断并加 `…`（按 Unicode 码点计）。
 * 另含 §23.c 的日志行格式。
 */

import { ErrorCode, ZephyrErrorInfo } from './Model';

/** §20.b：mihomo 缺地理数据时错误串的前缀。 */
export const GEODATA_MISSING: string = 'geodata missing:';

/** 详情最多显示的字符数（与核心 MAX_DIAGNOSTIC_CHARS 一致）。 */
export const MAX_DIAGNOSTIC_CHARS: number = 240;

/** URL 到这些字符为止（同核心 is_url_end / Android 正则）。 */
const URL_END: string = '"\'<>`）」，。';

function isSpace(c: string): boolean {
  return c.trim().length === 0;
}

function isUrlEnd(c: string): boolean {
  return isSpace(c) || URL_END.indexOf(c) >= 0;
}

/** 按码点拆分（不切断代理对）。 */
function codePoints(s: string): string[] {
  const out: string[] = [];
  let i = 0;
  while (i < s.length) {
    const cp = s.codePointAt(i) ?? 0;
    const n = cp > 0xFFFF ? 2 : 1;
    out.push(s.substring(i, i + n));
    i += n;
  }
  return out;
}

export class Diagnostics {
  /** `https://user:pw@sub.example.com:8443/api?token=x` → `https://sub.example.com:8443/•••`。 */
  static redactUrl(url: string): string {
    const sep = url.indexOf('://');
    const scheme = url.substring(0, sep);
    const rest = url.substring(sep + 3);
    let end = rest.length;
    for (const ch of ['/', '?', '#']) {
      const k = rest.indexOf(ch);
      if (k >= 0 && k < end) {
        end = k;
      }
    }
    const authority = rest.substring(0, end);
    const at = authority.lastIndexOf('@');
    const host = at >= 0 ? authority.substring(at + 1) : authority;
    const tail = rest.length > authority.length || at >= 0;
    return scheme + '://' + host + (tail ? '/•••' : '');
  }

  static fallbackRedact(text: string): string {
    const folded = text.trim().split(/\s+/).filter((w: string) => w.length > 0).join(' ');
    let out = '';
    let rest = folded;
    while (true) {
      const lower = rest.toLowerCase();
      const a = lower.indexOf('https://');
      const b = lower.indexOf('http://');
      const i = a < 0 ? b : (b < 0 ? a : Math.min(a, b));
      if (i < 0) {
        out += rest;
        break;
      }
      out += rest.substring(0, i);
      const tail = rest.substring(i);
      let end = tail.indexOf('://') + 3;
      while (end < tail.length && !isUrlEnd(tail.charAt(end))) {
        end++;
      }
      out += Diagnostics.redactUrl(tail.substring(0, end));
      rest = tail.substring(end);
    }
    const cps = codePoints(out);
    if (cps.length <= MAX_DIAGNOSTIC_CHARS) {
      return out;
    }
    return cps.slice(0, MAX_DIAGNOSTIC_CHARS).join('') + '…';
  }

  /** §20.d③（同 Android ReconnectBackoff.isGeodataMissing）：core_crashed 且原文以 `geodata missing:` 开头。 */
  static isGeodataMissing(e: ZephyrErrorInfo | undefined): boolean {
    return e !== undefined && e.code === ErrorCode.CORE_CRASHED && e.message.trimStart().toLowerCase().startsWith(GEODATA_MISSING);
  }

  /** §22.b：首页折叠「错误详情」的文本 = redact(message)；平台不再自己折叠 / 截断。脱敏后为空 → undefined（不显示）。 */
  static failureDetail(e: ZephyrErrorInfo, redact: (text: string) => string): string | undefined {
    const d = redact(e.message).trim();
    return d.length > 0 ? d : undefined;
  }

  /** §23.c：非空时的那一行 info 日志；空表 → undefined（不打）。 */
  static runtimeNotesLine(notes: string[]): string | undefined {
    if (notes.length === 0) {
      return undefined;
    }
    return 'runtime config keeps subscription keys: ' + notes.join(', ');
  }
}
