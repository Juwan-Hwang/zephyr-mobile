/*
 * 本地代理凭据（契约 §16.g①，对照 Android LocalProxyCredentials.kt / iOS 钥匙串）：`zephyr:<24 位>`，字母表去掉易混的
 * 0 O 1 l I，CSPRNG（cryptoFramework.createRandom）拒绝采样，不用 Math.random。
 * 存储：@kit.AssetStoreKit（关键资产，设备首次解锁后可读，不随备份迁移），UI 与 VPN 扩展两个进程同一应用身份读同一条。
 * 失败关闭：读不到 / 存不进 → 抛错或 undefined，调用方不开本地代理，**绝不**退回无密码监听。
 * 生成只在 UI 进程（NativeEngine.localProxyCredential，连接前 ConnectionCoordinator 先确保存在）；扩展只读（peek）。
 */
import { asset } from '@kit.AssetStoreKit';
import { BusinessError } from '@kit.BasicServicesKit';
import { cryptoFramework } from '@kit.CryptoArchitectureKit';

/** 机密存储后端（真机 Asset；测试用内存实现）。 */
export interface SecretBackend {
  /** 没有 → undefined；读失败抛错。 */
  read(): Promise<string | undefined>;
  /** 新建或覆盖；失败抛错。 */
  write(value: string): Promise<void>;
}

/** n 个随机字节。 */
export type RandomBytes = (n: number) => Uint8Array;

export class LocalProxyCredentials {
  static readonly USER: string = 'zephyr';
  static readonly ALPHABET: string = 'abcdefghijkmnpqrstuvwxyzABCDEFGHJKLMNPQRSTUVWXYZ23456789';
  static readonly LENGTH: number = 24;

  private backend: SecretBackend;
  private random: RandomBytes;

  constructor(backend: SecretBackend, random?: RandomBytes) {
    this.backend = backend;
    this.random = random ?? LocalProxyCredentials.secureRandom;
  }

  /** 真机：Asset + CSPRNG。 */
  static device(): LocalProxyCredentials {
    return new LocalProxyCredentials(new AssetSecretBackend(LocalProxyCredentials.ALIAS));
  }

  static readonly ALIAS: string = 'zephyr.local-proxy-credential';

  static secureRandom(n: number): Uint8Array {
    return cryptoFramework.createRandom().generateRandomSync(n).data;
  }

  /** 纯函数：拒绝采样（字母表 56 个，字节 < 224 才用），没有模偏差。 */
  static generate(random: RandomBytes): string {
    const a = LocalProxyCredentials.ALPHABET;
    const limit = Math.floor(256 / a.length) * a.length;
    let pw = '';
    let guard = 0;
    while (pw.length < LocalProxyCredentials.LENGTH) {
      const bytes = random(LocalProxyCredentials.LENGTH * 2);
      for (let i = 0; i < bytes.length && pw.length < LocalProxyCredentials.LENGTH; i++) {
        if (bytes[i] < limit) {
          pw += a.charAt(bytes[i] % a.length);
        }
      }
      guard++;
      if (guard > 64) {
        throw new Error('random source exhausted');
      }
    }
    return LocalProxyCredentials.USER + ':' + pw;
  }

  static isValid(c: string | undefined): boolean {
    if (c === undefined) {
      return false;
    }
    const prefix = LocalProxyCredentials.USER + ':';
    if (!c.startsWith(prefix) || c.length !== prefix.length + LocalProxyCredentials.LENGTH) {
      return false;
    }
    for (let i = prefix.length; i < c.length; i++) {
      if (LocalProxyCredentials.ALPHABET.indexOf(c.charAt(i)) < 0) {
        return false;
      }
    }
    return true;
  }

  /** 已有有效凭据 → 它；没有（或格式坏了）→ 生成、存好再返回。存不进抛错。 */
  async get(): Promise<string> {
    const cur = await this.backend.read();
    if (cur !== undefined && LocalProxyCredentials.isValid(cur)) {
      return cur;
    }
    const fresh = LocalProxyCredentials.generate(this.random);
    await this.backend.write(fresh);
    return fresh;
  }

  /** 只读（扩展进程）：没有 / 无效 / 读失败 → undefined。 */
  async peek(): Promise<string | undefined> {
    try {
      const cur = await this.backend.read();
      return cur !== undefined && LocalProxyCredentials.isValid(cur) ? cur : undefined;
    } catch (e) {
      return undefined;
    }
  }

  /** 换一个新的并保存，返回新值。 */
  async reset(): Promise<string> {
    const fresh = LocalProxyCredentials.generate(this.random);
    await this.backend.write(fresh);
    return fresh;
  }

  /** §16.b③：热重载失败时放回旧值。 */
  async restore(previous: string): Promise<void> {
    await this.backend.write(previous);
  }
}

/** ASCII（凭据只含字母数字和冒号）↔ 字节，不引 util.TextEncoder。 */
export function asciiBytes(s: string): Uint8Array {
  const b = new Uint8Array(s.length);
  for (let i = 0; i < s.length; i++) {
    b[i] = s.charCodeAt(i) & 0x7f;
  }
  return b;
}

export function asciiString(b: Uint8Array): string {
  let s = '';
  for (let i = 0; i < b.length; i++) {
    s += String.fromCharCode(b[i]);
  }
  return s;
}

/** @kit.AssetStoreKit：一条 alias 的关键资产。 */
export class AssetSecretBackend implements SecretBackend {
  /** asset.ErrorCode.NOT_FOUND */
  static readonly NOT_FOUND: number = 24000002;
  private alias: string;

  constructor(alias: string) {
    this.alias = alias;
  }

  private query(): asset.AssetMap {
    const q: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    q.set(asset.Tag.ALIAS, asciiBytes(this.alias));
    return q;
  }

  async read(): Promise<string | undefined> {
    const q = this.query();
    q.set(asset.Tag.RETURN_TYPE, asset.ReturnType.ALL);
    let res: asset.AssetMap[];
    try {
      res = await asset.query(q);
    } catch (e) {
      if (AssetSecretBackend.code(e as Object) === AssetSecretBackend.NOT_FOUND) {
        return undefined;
      }
      throw e as Error;
    }
    if (res.length === 0) {
      return undefined;
    }
    const v = res[0].get(asset.Tag.SECRET);
    return v instanceof Uint8Array ? asciiString(v as Uint8Array) : undefined;
  }

  async write(value: string): Promise<void> {
    const upd: asset.AssetMap = new Map<asset.Tag, asset.Value>();
    upd.set(asset.Tag.SECRET, asciiBytes(value));
    try {
      await asset.update(this.query(), upd);
      return;
    } catch (e) {
      if (AssetSecretBackend.code(e as Object) !== AssetSecretBackend.NOT_FOUND) {
        throw e as Error;
      }
    }
    const a = this.query();
    a.set(asset.Tag.SECRET, asciiBytes(value));
    // 设备首次解锁后可读：VPN 扩展可能在锁屏时被系统拉起（始终开启）。
    a.set(asset.Tag.ACCESSIBILITY, asset.Accessibility.DEVICE_FIRST_UNLOCKED);
    await asset.add(a);
  }

  private static code(e: Object): number {
    const c = (e as BusinessError).code;
    return typeof c === 'number' ? c : -1;
  }
}
