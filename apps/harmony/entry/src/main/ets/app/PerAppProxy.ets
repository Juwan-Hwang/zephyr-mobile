/*
 * 分应用代理（M3，鸿蒙平台扩展）的纯逻辑：设置模型、校验、编解码、交给 VpnConfig 的两份名单。
 *
 * 契约位置：§16.c 把 Android `excludedApps` 登记为契约外扩展（E14，v1 无入口）；§21.c 规定分应用一律走系统 VPN API，
 * 不写进 mihomo 的 tun 配置。鸿蒙这里同样只用 VpnConfig：
 * - 关闭（默认）：所有应用走隧道（本 App 自身照旧在 blockedApplications，§17.a）；
 * - 仅所选应用走代理：VpnConfig.trustedApplications = 名单（本 App 不在名单里，自然不进隧道）；名单为空按“关闭”处理；
 * - 所选应用不走代理：VpnConfig.blockedApplications = 本 App + 名单（同 Android addDisallowedApplication）。
 * 改动“需重连”（同 tun 设置，§16.c）：tun 建好后名单不能热改，设置页提示“重新连接后生效”。
 * 存在 UI 进程的 preferences（键 PER_APP_KEY），不进核心 Settings（不是契约字段）；连接时写进启动意图，
 * 扩展与看门狗重拉都按意图里的名单。
 * 已安装应用列表对普通应用不开放（getAllBundleInfo 是系统接口），名单靠系统应用选择器（需受限权限，拿不到时隐藏）
 * 或手动输入包名；系统返回的应用名只用于显示。
 */

export const PER_APP_KEY: string = 'per_app_v1';
export const PER_APP_MAX: number = 200;
const BUNDLE_MAX_LEN: number = 128;

export enum PerAppMode {
  OFF = 'off',
  /** 仅名单里的应用走代理。 */
  ALLOW = 'allow',
  /** 名单里的应用不走代理。 */
  DENY = 'deny'
}

export const PER_APP_MODES: PerAppMode[] = [PerAppMode.OFF, PerAppMode.ALLOW, PerAppMode.DENY];

export interface PerAppEntry {
  bundle: string;
  /** 系统选择器给的应用名（只显示）；手动输入的为空。 */
  label: string;
}

export interface PerAppConfig {
  v: number;
  mode: PerAppMode;
  apps: PerAppEntry[];
}

/** VpnConfig 用的两份名单（不含本 App；本 App 由 buildVpnConfig 另加进 blocked）。 */
export interface PerAppLists {
  allowed: string[];
  excluded: string[];
}

export enum PerAppAddResult {
  OK = 'ok',
  INVALID = 'invalid',
  DUPLICATE = 'duplicate',
  SELF = 'self',
  FULL = 'full'
}

export function defaultPerApp(): PerAppConfig {
  const c: PerAppConfig = { v: 1, mode: PerAppMode.OFF, apps: [] };
  return c;
}

export class PerAppProxy {
  /** 包名：字母开头、点分至少两段、每段字母数字下划线，≤ 128（与 Android 包名规则一致，鸿蒙 bundleName 相同形状）。 */
  static validBundle(s: string): boolean {
    const t = s.trim();
    return t.length > 0 && t.length <= BUNDLE_MAX_LEN && new RegExp('^[A-Za-z][A-Za-z0-9_]*(\\.[A-Za-z0-9_]+)+$').test(t);
  }

  static modeOf(v: string | undefined | null): PerAppMode {
    return v === 'allow' ? PerAppMode.ALLOW : v === 'deny' ? PerAppMode.DENY : PerAppMode.OFF;
  }

  static check(c: PerAppConfig, bundle: string, self: string): PerAppAddResult {
    const b = bundle.trim();
    if (!PerAppProxy.validBundle(b)) {
      return PerAppAddResult.INVALID;
    }
    if (b === self) {
      return PerAppAddResult.SELF;
    }
    if (c.apps.some((e: PerAppEntry) => e.bundle === b)) {
      return PerAppAddResult.DUPLICATE;
    }
    if (c.apps.length >= PER_APP_MAX) {
      return PerAppAddResult.FULL;
    }
    return PerAppAddResult.OK;
  }

  /** 加一个（不合法 / 重复 / 本 App / 满了 → undefined）。 */
  static add(c: PerAppConfig, bundle: string, label: string, self: string): PerAppConfig | undefined {
    if (PerAppProxy.check(c, bundle, self) !== PerAppAddResult.OK) {
      return undefined;
    }
    const e: PerAppEntry = { bundle: bundle.trim(), label: label.trim() };
    const next: PerAppConfig = { v: 1, mode: c.mode, apps: c.apps.concat([e]) };
    return next;
  }

  /** 选择器一次返回多个：逐个加，跳过不能加的；已有的更新应用名。 */
  static merge(c: PerAppConfig, picked: PerAppEntry[], self: string): PerAppConfig {
    let cur: PerAppConfig = { v: 1, mode: c.mode, apps: c.apps.slice() };
    for (const p of picked) {
      const i = cur.apps.findIndex((e: PerAppEntry) => e.bundle === p.bundle.trim());
      if (i >= 0) {
        if (p.label.trim().length > 0) {
          const upd: PerAppEntry = { bundle: cur.apps[i].bundle, label: p.label.trim() };
          cur.apps[i] = upd;
        }
        continue;
      }
      const n = PerAppProxy.add(cur, p.bundle, p.label, self);
      if (n !== undefined) {
        cur = n;
      }
    }
    return cur;
  }

  static remove(c: PerAppConfig, bundle: string): PerAppConfig {
    const next: PerAppConfig = { v: 1, mode: c.mode, apps: c.apps.filter((e: PerAppEntry) => e.bundle !== bundle) };
    return next;
  }

  static withMode(c: PerAppConfig, mode: PerAppMode): PerAppConfig {
    const next: PerAppConfig = { v: 1, mode: mode, apps: c.apps.slice() };
    return next;
  }

  /** 实际生效的名单：仅所选 + 空名单 = 关闭；本 App 一律剔除。 */
  static lists(c: PerAppConfig, self: string): PerAppLists {
    const bundles = c.apps.map((e: PerAppEntry) => e.bundle).filter((b: string) => b !== self && PerAppProxy.validBundle(b));
    const out: PerAppLists = { allowed: [], excluded: [] };
    if (c.mode === PerAppMode.ALLOW && bundles.length > 0) {
      out.allowed = bundles;
    } else if (c.mode === PerAppMode.DENY) {
      out.excluded = bundles;
    }
    return out;
  }

  /** 两份配置生效名单是否不同（设置页据此在已连接时提示“重新连接后生效”）。 */
  static differs(a: PerAppConfig, b: PerAppConfig, self: string): boolean {
    const x = PerAppProxy.lists(a, self);
    const y = PerAppProxy.lists(b, self);
    return x.allowed.join(',') !== y.allowed.join(',') || x.excluded.join(',') !== y.excluded.join(',');
  }

  static encode(c: PerAppConfig): string {
    return JSON.stringify(c);
  }

  /** 宽松解码（同 §16.c E42）：坏文件 → 默认；坏条目逐个丢掉，不整份作废。 */
  static decode(text: string | undefined): PerAppConfig {
    const out = defaultPerApp();
    if (text === undefined || text.length === 0) {
      return out;
    }
    let o: PerAppConfig;
    try {
      o = JSON.parse(text) as PerAppConfig;
    } catch (e) {
      return out;
    }
    if (o === null || typeof o !== 'object') {
      return out;
    }
    out.mode = PerAppProxy.modeOf(o.mode as string);
    if (Array.isArray(o.apps)) {
      for (const e of o.apps) {
        if (e === null || typeof e !== 'object' || typeof e.bundle !== 'string' || !PerAppProxy.validBundle(e.bundle) ||
          out.apps.some((x: PerAppEntry) => x.bundle === e.bundle.trim()) || out.apps.length >= PER_APP_MAX) {
          continue;
        }
        const entry: PerAppEntry = { bundle: e.bundle.trim(), label: typeof e.label === 'string' ? e.label : '' };
        out.apps.push(entry);
      }
    }
    return out;
  }
}
