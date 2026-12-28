/*
 * 会话级主机例外（“始终应用”关闭的覆写）：核心不落盘（SceneStore::save 滤掉 persistent=false），只存在 UI 进程打开的那份核心里；
 * 扩展每次重载都重新打开核心，会丢掉它们（HeyDeer #357 High）。所以 UI 把当前会话级例外写进 filesDir/vpn/session-overrides.json，
 * 扩展打开核心后按它补上（persistent=false），再生成配置。单写者 = UI；与 UI 进程里那份核心同生命周期（UI 启动时清空）。
 */
import { readFileText, VPN_DIR, writeFileAtomic } from './StartIntent';

export const SESSION_OVERRIDES_FILE: string = 'session-overrides.json';

export interface SessionOverrideItem {
  host: string;
  /** core-ohos TraceTarget：'direct' | 'scene' | 'reject' … 不含 'unchanged'。 */
  target: string;
  sceneId: string | undefined;
}

interface SessionOverridesFile {
  v: number;
  items: SessionOverrideItem[];
}

export class SessionOverridesCodec {
  static encode(items: SessionOverrideItem[]): string {
    const f: SessionOverridesFile = { v: 1, items: items };
    return JSON.stringify(f);
  }

  static decode(text: string | undefined): SessionOverrideItem[] {
    const out: SessionOverrideItem[] = [];
    if (text === undefined) {
      return out;
    }
    let f: SessionOverridesFile;
    try {
      f = JSON.parse(text) as SessionOverridesFile;
    } catch (e) {
      return out;
    }
    if (f === null || typeof f !== 'object' || f.v !== 1 || !Array.isArray(f.items)) {
      return out;
    }
    for (const it of f.items) {
      if (it !== null && typeof it === 'object' && typeof it.host === 'string' && it.host.length > 0 &&
        typeof it.target === 'string' && it.target !== 'unchanged') {
        const o: SessionOverrideItem = {
          host: it.host, target: it.target, sceneId: typeof it.sceneId === 'string' ? it.sceneId : undefined
        };
        out.push(o);
      }
    }
    return out;
  }
}

export class SessionOverridesStore {
  private dir: string;

  constructor(filesDir: string) {
    this.dir = filesDir + '/' + VPN_DIR;
  }

  read(): SessionOverrideItem[] {
    return SessionOverridesCodec.decode(readFileText(this.dir, SESSION_OVERRIDES_FILE));
  }

  write(items: SessionOverrideItem[]): void {
    writeFileAtomic(this.dir, SESSION_OVERRIDES_FILE, SessionOverridesCodec.encode(items));
  }
}
