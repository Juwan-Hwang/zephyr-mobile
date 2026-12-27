/*
 * 契约 §14.u：隧道未连接时的测速 = App 进程里到 server:port 的 TCP 握手时间（对照 Android TcpPinger）。
 * 并发 32（进程级共享名额），超时 3 s 记 -1；先解析域名（解析时间不算进握手）。host 只在本进程内使用、不展示。
 * App 自身在 blockedApplications 里（VpnConfigBuilder），连着隧道时这些 socket 也走物理网络。
 */
import { connection, socket } from '@kit.NetworkKit';

export interface PingTarget {
  id: bigint;
  host: string;
  port: number;
}

export interface PingResult {
  id: bigint;
  /** 毫秒；-1 = 超时 / 失败 */
  ms: number;
}

/** 一次握手：resolve 毫秒，失败 / 超时 resolve -1（不抛）。 */
export type TcpProbe = (host: string, port: number, timeoutMs: number) => Promise<number>;

export class TcpPinger {
  static readonly CONCURRENCY: number = 32;
  static readonly TIMEOUT_MS: number = 3000;
  private static inFlight: number = 0;
  private static waiters: Array<() => void> = [];

  private static async acquire(): Promise<void> {
    if (TcpPinger.inFlight < TcpPinger.CONCURRENCY) {
      TcpPinger.inFlight++;
      return;
    }
    await new Promise<void>((resolve: () => void) => {
      TcpPinger.waiters.push(resolve);
    });
    TcpPinger.inFlight++;
  }

  private static release(): void {
    TcpPinger.inFlight--;
    const w = TcpPinger.waiters.shift();
    if (w !== undefined) {
      w();
    }
  }

  /** 全部目标并发测（进程级 32 个名额），结果顺序同 targets。 */
  static async pingAll(targets: PingTarget[], probe?: TcpProbe): Promise<PingResult[]> {
    const p: TcpProbe = probe ?? TcpPinger.probe;
    const jobs: Promise<PingResult>[] = targets.map(async (t: PingTarget): Promise<PingResult> => {
      await TcpPinger.acquire();
      let ms = -1;
      try {
        ms = await p(t.host, t.port, TcpPinger.TIMEOUT_MS);
      } catch (e) {
        ms = -1;
      } finally {
        TcpPinger.release();
      }
      const r: PingResult = { id: t.id, ms: ms };
      return r;
    });
    return Promise.all(jobs);
  }

  static isIpLiteral(h: string): boolean {
    if (h.indexOf(':') >= 0) {
      return true;
    }
    const parts = h.split('.');
    if (parts.length !== 4) {
      return false;
    }
    for (const p of parts) {
      if (p.length === 0 || p.length > 3) {
        return false;
      }
      for (let i = 0; i < p.length; i++) {
        const c = p.charCodeAt(i);
        if (c < 48 || c > 57) {
          return false;
        }
      }
    }
    return true;
  }

  /** 真机：DNS（必要时）→ TCPSocket.connect（timeout）→ close。 */
  static async probe(host: string, port: number, timeoutMs: number): Promise<number> {
    let ip = host.startsWith('[') && host.endsWith(']') ? host.substring(1, host.length - 1) : host;
    if (!TcpPinger.isIpLiteral(ip)) {
      try {
        const addrs = await connection.getAddressesByName(ip);
        if (addrs.length === 0) {
          return -1;
        }
        ip = addrs[0].address;
      } catch (e) {
        return -1;
      }
    }
    const family = ip.indexOf(':') >= 0 ? 2 : 1;
    const tcp = socket.constructTCPSocketInstance();
    const started = Date.now();
    try {
      await tcp.connect({ address: { address: ip, port: port, family: family }, timeout: timeoutMs });
      const ms = Date.now() - started;
      return ms > timeoutMs ? -1 : Math.max(0, ms);
    } catch (e) {
      return -1;
    } finally {
      tcp.close().catch(() => {});
    }
  }
}
