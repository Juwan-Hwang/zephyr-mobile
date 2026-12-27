/*
 * 运行中 mihomo 的成员按名字寻址（核心的节点库按行 id），对照 Android LivePort.kt 的 LiveNames。
 * idOf：64 位 FNV-1a → 负的 bigint，与核心的非负行 id 不相交；同名同 id（跨进程、跨重启稳定）。
 */
import { NodeId } from '../Model';

const FNV_OFFSET: bigint = BigInt('0xcbf29ce484222325');
const FNV_PRIME: bigint = BigInt('0x100000001b3');
const MASK64: bigint = BigInt('0xffffffffffffffff');

class RegionKeys {
  code: string;
  keys: string[];

  constructor(code: string, keys: string[]) {
    this.code = code;
    this.keys = keys;
  }
}

const REGION_KEYS: RegionKeys[] = [
  new RegionKeys('HK', ['香港', 'HK', 'HONG KONG', '🇭🇰']),
  new RegionKeys('TW', ['台湾', '台灣', 'TW', 'TAIWAN', '🇹🇼']),
  new RegionKeys('JP', ['日本', '东京', '大阪', 'JP', 'JAPAN', 'TOKYO', '🇯🇵']),
  new RegionKeys('SG', ['新加坡', '狮城', 'SG', 'SINGAPORE', '🇸🇬']),
  new RegionKeys('US', ['美国', '洛杉矶', '圣何塞', 'US', 'USA', 'UNITED STATES', '🇺🇸']),
  new RegionKeys('KR', ['韩国', '首尔', 'KR', 'KOREA', '🇰🇷']),
  new RegionKeys('GB', ['英国', '伦敦', 'UK', 'GB', 'UNITED KINGDOM', '🇬🇧']),
  new RegionKeys('DE', ['德国', '法兰克福', 'DE', 'GERMANY', '🇩🇪']),
  new RegionKeys('FR', ['法国', 'FR', 'FRANCE', '🇫🇷']),
  new RegionKeys('CA', ['加拿大', 'CANADA', '🇨🇦']),
  new RegionKeys('AU', ['澳大利亚', '澳洲', 'AU', 'AUSTRALIA', '🇦🇺']),
  new RegionKeys('IN', ['印度', 'INDIA', '🇮🇳']),
  new RegionKeys('TR', ['土耳其', 'TR', 'TURKEY', '🇹🇷']),
  new RegionKeys('RU', ['俄罗斯', 'RU', 'RUSSIA', '🇷🇺']),
  new RegionKeys('NL', ['荷兰', 'NL', 'NETHERLANDS', '🇳🇱'])
];

function isUpperWord(k: string): boolean {
  if (k.length > 3) {
    return false;
  }
  for (let i = 0; i < k.length; i++) {
    const c = k.charCodeAt(i);
    if (c < 65 || c > 90) {
      return false;
    }
  }
  return true;
}

function isUpper(c: string): boolean {
  return c.length > 0 && c >= 'A' && c <= 'Z';
}

/** 短的大写代码（HK / US）要整词匹配，免得 "SUS" 认成 US。 */
function containsWord(n: string, k: string): boolean {
  let from = 0;
  while (true) {
    const i = n.indexOf(k, from);
    if (i < 0) {
      return false;
    }
    const before = i > 0 ? n.charAt(i - 1) : '';
    const after = i + k.length < n.length ? n.charAt(i + k.length) : '';
    if (!isUpper(before) && !isUpper(after)) {
      return true;
    }
    from = i + 1;
  }
}

const BUILTIN: string[] = ['DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'COMPATIBLE', 'GLOBAL'];

export class LiveNames {
  static idOf(name: string): NodeId {
    let h = FNV_OFFSET;
    for (let i = 0; i < name.length; i++) {
      h = h ^ BigInt(name.charCodeAt(i));
      h = (h * FNV_PRIME) & MASK64;
    }
    return -((h >> BigInt(2)) + BigInt(1));
  }

  static isBuiltin(name: string): boolean {
    return BUILTIN.indexOf(name) >= 0;
  }

  /** 节点名里的地区代码（运行中的组很小；节点库由核心识别）。认不出 → 'UN'。 */
  static regionOf(name: string): string {
    const n = name.toUpperCase();
    for (const r of REGION_KEYS) {
      for (const k of r.keys) {
        if (isUpperWord(k) ? containsWord(n, k) : n.indexOf(k) >= 0) {
          return r.code;
        }
      }
    }
    return 'UN';
  }
}

/** §16.b③ 连接中要求的重载：排队，连上后补一次（多次合并为一次；只要有一个不是 onlyIfChanged 就强制）。 */
export class PendingReload {
  private queued: boolean = false;
  private onlyIfChanged: boolean = true;

  add(onlyIfChanged: boolean): void {
    this.onlyIfChanged = this.queued ? this.onlyIfChanged && onlyIfChanged : onlyIfChanged;
    this.queued = true;
  }

  /** 取出并清空；没有排队 → undefined。force：无论排没排都要一次（强制重载）。 */
  take(force: boolean): boolean | undefined {
    if (!this.queued && !force) {
      return undefined;
    }
    const r = force ? false : this.onlyIfChanged;
    this.queued = false;
    this.onlyIfChanged = true;
    return r;
  }

  get pending(): boolean {
    return this.queued;
  }
}
