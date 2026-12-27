/*
 * 订阅拉取的平台一半（契约 §16.i，对照 Android SubscriptionFetcher.kt）：只管 HTTP。解析、校验、存储、userinfo
 * 都在核心。错误码（§16.i⑤）：离线 → network_unavailable；DNS、超时、TLS、非 2xx、超大、重定向过多、SSRF 拒绝 →
 * subscription_fetch_failed；URL 不合法 → subscription_invalid（核心 fetchTarget 判定）。
 *
 * 与 Android 的差异（待补，见 docs/M1-native-engine.md）：鸿蒙 http 模块自己跟随重定向（maxRedirects = 5），
 * 拿不到每一跳，所以只校验首跳主机的解析结果（isPublicFetchAddress），没有逐跳校验与 https → http 降级拦截。
 */
import { connection, http } from '@kit.NetworkKit';
import { ErrorCode } from '../Model';
import { ZephyrError } from '../ZephyrEngine';
import { CoreCall, CoreErrors } from '../CoreErrors';
import { CoreBindings } from './CoreBindings';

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
  static readonly READ_TIMEOUT_MS: number = 30000;
  static readonly MAX_REDIRECTS: number = 5;
  static readonly NAME_MAX_CHARS: number = 64;

  static async fetch(core: CoreBindings, url: string, userAgent: string): Promise<FetchedBody> {
    let host = '';
    let userEnteredPrivate = false;
    try {
      const t = core.fetchTarget(url);
      host = t.host;
      userEnteredPrivate = t.userEnteredPrivate;
    } catch (e) {
      throw CoreErrors.from(e as Object, CoreCall.IMPORT_SUBSCRIPTION);
    }
    if (!userEnteredPrivate) {
      await SubscriptionFetch.checkPublic(core, host);
    }
    const req = http.createHttp();
    try {
      const hdr: Record<string, string> = { 'User-Agent': userAgent, 'Accept': '*/*' };
      const opts: http.HttpRequestOptions = {
        method: http.RequestMethod.GET,
        expectDataType: http.HttpDataType.STRING,
        usingCache: false,
        header: hdr,
        connectTimeout: SubscriptionFetch.CONNECT_TIMEOUT_MS,
        readTimeout: SubscriptionFetch.READ_TIMEOUT_MS,
        maxLimit: SubscriptionFetch.MAX_BYTES,
        maxRedirects: SubscriptionFetch.MAX_REDIRECTS
      };
      let resp: http.HttpResponse;
      try {
        resp = await req.request(url, opts);
      } catch (e) {
        throw new ZephyrError(SubscriptionFetch.offline() ? ErrorCode.NETWORK_UNAVAILABLE : ErrorCode.SUBSCRIPTION_FETCH_FAILED,
          'fetch: ' + SubscriptionFetch.describe(e as Object));
      }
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
    } finally {
      req.destroy();
    }
  }

  /** §16.i③：解析出的地址必须都是公网（用户手输的内网主机除外，由核心 fetchTarget 判定）。 */
  private static async checkPublic(core: CoreBindings, host: string): Promise<void> {
    if (core.isPublicFetchAddress(host)) {
      return; // IP 字面量
    }
    let addrs: connection.NetAddress[] = [];
    try {
      addrs = await connection.getAddressesByName(host);
    } catch (e) {
      throw new ZephyrError(SubscriptionFetch.offline() ? ErrorCode.NETWORK_UNAVAILABLE : ErrorCode.SUBSCRIPTION_FETCH_FAILED,
        'dns: ' + SubscriptionFetch.describe(e as Object));
    }
    if (addrs.length === 0) {
      throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'dns: no address');
    }
    for (const a of addrs) {
      if (!core.isPublicFetchAddress(a.address)) {
        throw new ZephyrError(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'refused non-public address');
      }
    }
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
