/*
 * 订阅拉取的平台一半（契约 §16.i，对照 Android SubscriptionFetcher.kt）：只管 HTTP。解析、校验、存储、userinfo
 * 都在核心。错误码（§16.i⑤）：离线 → network_unavailable；DNS、超时、TLS、非 2xx、超大、重定向过多、SSRF 拒绝 →
 * subscription_fetch_failed；URL 不合法 → subscription_invalid（核心 fetchTarget 判定）。
 *
 * 重定向（§16.i②③）：maxRedirects = 0 让 http 模块把 3xx 原样交回，这里手动跟随（最多 5 跳）：每一跳都解析 Location、
 * 经核心 fetchTarget 判定、校验解析出的地址为公网，拦截 https → http 降级；用户手输的内网主机只允许同主机跳转。
 */
import { connection, http } from '@kit.NetworkKit';
import { ErrorCode } from '../Model';
import { ZephyrError } from '../ZephyrEngine';
import { CoreCall, CoreErrors } from '../CoreErrors';
import { CoreBindings } from './CoreBindings';

interface FetchTargetInfo {
  host: string;
  userEnteredPrivate: boolean;
}

/** 隧道运行中经回环 mixed 端口拉取（§16.i④ / §17.d）；username / password 按端口当时的鉴权配置。 */
export interface FetchProxy {
  port: number;
  username?: string;
  password?: string;
}

/** 单跳请求（不跟随重定向）；timeoutMs = 本跳剩余的总预算。测试注入替身。 */
export type FetchTransport = (url: string, userAgent: string, proxy: FetchProxy | undefined, connectTimeoutMs: number,
  timeoutMs: number) => Promise<http.HttpResponse>;
/** 主机名 → 地址列表（系统 DNS）。 */
export type FetchResolver = (host: string) => Promise<string[]>;

export interface FetchOptions {
  userAgent: string;
  proxy?: FetchProxy;
  /** 默认 §16.i② 的 30 s（含 DNS、重定向、读完正文）。 */
  totalTimeoutMs?: number;
  clock?: () => number;
  transport?: FetchTransport;
  resolve?: FetchResolver;
}

export interface FetchedBody {
  body: string;
  /** 原样的 subscription-userinfo 响应头。 */
  userinfo?: string;
  /** Content-Disposition 里的文件名（去扩展名）。 */
  fileName?: string;
}

export class SubscriptionFetch {
  static readonly MAX_BYTES: number = 32 * 1024 * 1024;
  static readonly CONNECT_TIMEOUT_MS: number = 15000;
  /** §16.i②：整个请求（DNS、重定向、读完正文）的总时限。 */
  static readonly TOTAL_TIMEOUT_MS: number = 30000;
  static readonly MAX_REDIRECTS: number = 5;
  static readonly NAME_MAX_CHARS: number = 64;

  /** §16.i② / §17.d：`Zephyr/<App 版本> (HarmonyOS <系统版本>) clash.meta mihomo/<内置 mihomo 版本>`，缺的写 unknown。 */
  static userAgent(appVersion: string | undefined, osVersion: string | undefined, mihomoVersion: string | undefined): string {
    const v = (x: string | undefined): string => x !== undefined && x.trim().length > 0 ? x.trim() : 'unknown';
    return 'Zephyr/' + v(appVersion) + ' (HarmonyOS ' + v(osVersion) + ') clash.meta mihomo/' + v(mihomoVersion);
  }

  /**
   * 一个总截止时间（§16.i② 30 s）覆盖 DNS 校验、每一跳请求与读正文：每跳只拿剩余预算，用完 → subscription_fetch_failed。
   */
  static async fetch(core: CoreBindings, url: string, opts: FetchOptions): Promise<FetchedBody> {
    const clock: () => number = opts.clock ?? Date.now;
    const transport: FetchTransport = opts.transport ?? SubscriptionFetch.once;
    const resolve: FetchResolver = opts.resolve ?? SubscriptionFetch.systemResolve;
    const deadline = clock() + (opts.totalTimeoutMs ?? SubscriptionFetch.TOTAL_TIMEOUT_MS);
    const left = (): number => {
      const ms = deadline - clock();
      if (ms <= 0) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'fetch: timed out');
      }
      return ms;
    };
    let current = url;
    const origin: FetchTargetInfo = SubscriptionFetch.target(core, url);
    let resp: http.HttpResponse | undefined = undefined;
    for (let hop = 0; hop <= SubscriptionFetch.MAX_REDIRECTS; hop++) {
      const t = hop === 0 ? origin : SubscriptionFetch.target(core, current);
      if (hop > 0 && origin.userEnteredPrivate && t.host.toLowerCase() !== origin.host.toLowerCase()) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'refused redirect off the private host');
      }
      if (!origin.userEnteredPrivate) {
        await SubscriptionFetch.withDeadline(SubscriptionFetch.checkPublic(core, t.host, resolve), left());
      }
      const budget = left();
      resp = await SubscriptionFetch.withDeadline(transport(current, opts.userAgent, opts.proxy,
        Math.min(SubscriptionFetch.CONNECT_TIMEOUT_MS, budget), budget), budget);
      const c = resp.responseCode as number;
      if (c < 300 || c >= 400 || c === 304) {
        break;
      }
      const loc = SubscriptionFetch.header(resp.header as Record<string, string>, 'location');
      if (loc === undefined || loc.length === 0) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'http ' + c + ' without location');
      }
      if (hop === SubscriptionFetch.MAX_REDIRECTS) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'too many redirects');
      }
      const next = SubscriptionFetch.resolveLocation(current, loc);
      if (current.toLowerCase().startsWith('https://') && !next.toLowerCase().startsWith('https://')) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'refused https downgrade');
      }
      current = next;
    }
    if (resp === undefined) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'fetch: no response');
    }
    {
      const code = resp.responseCode as number;
      if (code < 200 || code >= 300) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'http ' + code);
      }
      const body = typeof resp.result === 'string' ? resp.result as string : '';
      const headers = resp.header as Record<string, string>;
      const out: FetchedBody = {
        body: body,
        userinfo: SubscriptionFetch.header(headers, 'subscription-userinfo'),
        fileName: SubscriptionFetch.nameFrom(SubscriptionFetch.header(headers, 'content-disposition'))
      };
      return out;
    }
  }

  private static target(core: CoreBindings, url: string): FetchTargetInfo {
    try {
      const t = core.fetchTarget(url);
      const r: FetchTargetInfo = { host: t.host, userEnteredPrivate: t.userEnteredPrivate };
      return r;
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.IMPORT_SUBSCRIPTION);
    }
  }

  /** 剩余预算到了就以超时失败（底层请求另有同样的 readTimeout，到点自己结束）。 */
  private static withDeadline<T>(p: Promise<T>, ms: number): Promise<T> {
    let timer: number = -1;
    const expire = new Promise<T>((resolve: (v: T) => void, reject: (e: Error) => void) => {
      timer = setTimeout(() => {
        reject(new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'fetch: timed out'));
      }, ms);
    });
    return Promise.race<T>([p, expire]).finally(() => {
      clearTimeout(timer);
    });
  }

  /** 单次请求，不跟随重定向；proxy = 回环 mixed 端口（隧道运行中）。 */
  static async once(url: string, userAgent: string, proxy: FetchProxy | undefined, connectTimeoutMs: number,
    timeoutMs: number): Promise<http.HttpResponse> {
    const req = http.createHttp();
    try {
      const hdr: Record<string, string> = { 'User-Agent': userAgent, 'Accept': '*/*' };
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        header: hdr,
        connectTimeout: Math.max(1, Math.floor(connectTimeoutMs)),
        readTimeout: Math.max(1, Math.floor(timeoutMs)),
        maxLimit: SubscriptionFetch.MAX_BYTES,
        maxRedirects: 0
      };
      if (proxy !== undefined) {
        const hp: connection.HttpProxy = { host: '127.0.0.1', port: proxy.port, exclusionList: [] };
        if (proxy.username !== undefined && proxy.password !== undefined) {
          hp.username = proxy.username;
          hp.password = proxy.password;
        }
        opts.usingProxy = hp;
      }
      try {
        return await req.request(url, opts);
      } catch (e) {
        throw new ZephyrError(SubscriptionFetch.offline() ? ErrorCode.NETWORK_UNAVAILABLE : ErrorCode.SUBSCRIPTION_FETCH_FAILED,
          'fetch: ' + SubscriptionFetch.describe(e as Object));
      }
    } finally {
      req.destroy();
    }
  }

  /** Location 可以是绝对 URL、//host/path、/path 或相对路径。 */
  static resolveLocation(base: string, loc: string): string {
    if (new RegExp('^[A-Za-z][A-Za-z0-9+.-]*://').test(loc)) {
      return loc;
    }
    const m = new RegExp('^([A-Za-z][A-Za-z0-9+.-]*:)//([^/?#]*)([^?#]*)').exec(base);
    if (m === null) {
      return loc;
    }
    const scheme = m[1];
    const auth = m[2];
    const path = m[3];
    if (loc.startsWith('//')) {
      return scheme + loc;
    }
    if (loc.startsWith('/')) {
      return scheme + '//' + auth + loc;
    }
    if (loc.startsWith('?')) {
      return scheme + '//' + auth + path + loc;
    }
    if (loc.startsWith('#')) {
      const q = new RegExp('^[A-Za-z][A-Za-z0-9+.-]*://[^/?#]*[^?#]*(\\?[^#]*)?').exec(base);
      return (q === null ? scheme + '//' + auth + path : q[0]) + loc;
    }
    const dir = path.substring(0, path.lastIndexOf('/') + 1);
    return scheme + '//' + auth + (dir.length === 0 ? '/' : dir) + loc;
  }

  /** §16.i③：解析出的地址必须都是公网（用户手输的内网主机除外，由核心 fetchTarget 判定）。 */
  private static async checkPublic(core: CoreBindings, host: string, resolve: FetchResolver): Promise<void> {
    if (core.isPublicFetchAddress(host)) {
      return; // IP 字面量
    }
    let addrs: string[] = [];
    try {
      addrs = await resolve(host);
    } catch (e) {
      throw new ZephyrError(SubscriptionFetch.offline() ? ErrorCode.NETWORK_UNAVAILABLE : ErrorCode.SUBSCRIPTION_FETCH_FAILED,
        'dns: ' + SubscriptionFetch.describe(e as Object));
    }
    if (addrs.length === 0) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'dns: no address');
    }
    for (const a of addrs) {
      if (!core.isPublicFetchAddress(a)) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'refused non-public address');
      }
    }
  }

  static async systemResolve(host: string): Promise<string[]> {
    const addrs = await connection.getAddressesByName(host);
    return addrs.map((a: connection.NetAddress) => a.address);
  }

  private static offline(): boolean {
    try {
      const h = connection.getDefaultNetSync();
      return h === undefined || h === null || h.netId === 0;
    } catch (e) {
      return false;
    }
  }

  private static describe(e: Object): string {
    return e instanceof Error ? (e as Error).message : JSON.stringify(e);
  }

  /** 响应头大小写不定：逐个比较小写名。 */
  static header(headers: Record<string, string> | undefined, name: string): string | undefined {
    if (headers === undefined || headers === null) {
      return undefined;
    }
    const keys = Object.keys(headers);
    for (const k of keys) {
      if (k.toLowerCase() === name) {
        const v = headers[k];
        return typeof v === 'string' ? v : String(v);
      }
    }
    return undefined;
  }

  /** Content-Disposition：filename*=UTF-8''Nebula%20Cloud.yaml 优先，其次 filename="…"；去扩展名、截到 64 字。 */
  static nameFrom(disposition: string | undefined): string | undefined {
    if (disposition === undefined) {
      return undefined;
    }
    let raw: string | undefined = undefined;
    const parts = disposition.split(';');
    for (const p of parts) {
      const t = p.trim();
      const lower = t.toLowerCase();
      if (lower.startsWith('filename*=')) {
        const v = t.substring('filename*='.length);
        const i = v.indexOf("''");
        try {
          raw = decodeURIComponent(i >= 0 ? v.substring(i + 2) : v);
        } catch (e) {
          raw = undefined;
        }
        break;
      }
      if (lower.startsWith('filename=') && raw === undefined) {
        raw = t.substring('filename='.length).replace(new RegExp('^"|"$', 'g'), '');
      }
    }
    if (raw === undefined) {
      return undefined;
    }
    const dot = raw.lastIndexOf('.');
    const base = (dot > 0 ? raw.substring(0, dot) : raw).trim();
    if (base.length === 0) {
      return undefined;
    }
    return SubscriptionFetch.clipUtf8(base, SubscriptionFetch.NAME_MAX_CHARS);
  }

  /** 按 UTF-8 字节数截断（不拆码点），§16.i②。 */
  static clipUtf8(s: string, maxBytes: number): string {
    let bytes = 0;
    let out = '';
    for (const ch of s) {
      const cp = ch.codePointAt(0) as number;
      const n = cp < 0x80 ? 1 : cp < 0x800 ? 2 : cp < 0x10000 ? 3 : 4;
      if (bytes + n > maxBytes) {
        break;
      }
      bytes += n;
      out += ch;
    }
    return out;
  }
}
