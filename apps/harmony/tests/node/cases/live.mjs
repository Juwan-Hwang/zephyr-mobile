// M1c：运行中内核的跨进程通道（vpn/LiveChannel.ets）、扩展采样（LiveSampler）、热重载协议、本地代理凭据、
// 运行中成员名（LiveNames）、TCP 握手并发、rawfile 地理数据挑选。不需要 .so。
import fs from 'node:fs';
import os from 'node:os';
const {
  TrafficHistory, UsageLedger, UsageCodec, KernelLogWriter, KernelLogTail, KernelLogCodec, ZmLogs, LiveStore, utf8Bytes,
  configFingerprint, ReloadCodec, emptyUsage
} = await import('../.out/rt/vpn/LiveChannel.ts');
const { LiveSampler } = await import('../.out/rt/vpn/LiveSampler.ts');
const { LocalProxyCredentials } = await import('../.out/rt/vpn/LocalProxyCredentials.ts');
const { LiveNames, PendingReload } = await import('../.out/rt/engine/native/LiveNames.ts');
const { TcpPinger } = await import('../.out/rt/engine/native/TcpPinger.ts');
const { BundledGeodata } = await import('../.out/rt/vpn/BundledGeodata.ts');
const { TunStartCheck, NativeTunBridge } = await import('../.out/rt/vpn/TunBridge.ts');
const { StartIntentStore } = await import('../.out/rt/vpn/StartIntent.ts');
let bad = 0;
const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
const dir = fs.mkdtempSync(os.tmpdir() + '/zlive-');
try {
  // TrafficHistory：同一秒替换、容量、时钟回拨清空、recent 窗口
  const h = new TrafficHistory(3);
  h.record({ at: 1000, upBps: 1, downBps: 1 });
  h.record({ at: 1500, upBps: 2, downBps: 2 });
  ok(h.all().length === 1 && h.all()[0].upBps === 2, 'same second replaces');
  for (let i = 2; i <= 5; i++) h.record({ at: i * 1000, upBps: i, downBps: i });
  ok(h.all().length === 3 && h.all()[0].at === 3000, 'capacity');
  ok(h.recent(2, 5000).map((s) => s.at).join() === '4000,5000', 'recent window');
  h.record({ at: 100, upBps: 0, downBps: 0 });
  ok(h.all().length === 1, 'clock back clears');

  // UsageLedger：重启计数、跨天、在线时长
  const clock = (now) => ({ day: now < 86400000 ? 'd1' : 'd2', hour: Math.floor(now / 3600000) % 24 });
  const L = new UsageLedger(undefined, clock);
  L.record(1000, 3600000);            // 首次：全部算
  L.record(1500, 3600000 + 1000);     // +500，在线 1 s
  L.tunnelStarted();
  L.record(200, 3600000 + 5000);      // 新内核：200 全算，不算在线
  L.record(100, 3600000 + 6000);      // 计数变小：100 全算
  const t1 = L.today(3600000 + 6000);
  ok(UsageLedger.total(t1) === 1800 && t1.hourly[1] === 1800 && t1.onlineMs === 2000, 'ledger ' + JSON.stringify(t1));
  L.record(400, 86400000 + 10);       // 跨天：新的一天从 300 增量起
  ok(UsageLedger.total(L.today(86400000 + 10)) === 300 && L.state.day === 'd2', 'new day');
  ok(UsageLedger.total(new UsageLedger(L.state, clock).today(5)) === 0, 'stale day → zero');
  ok(UsageCodec.decode(JSON.stringify({ v: 1, ledger: emptyUsage('x'), recent: [{ at: 1, upBps: 2, downBps: 3 }, { bad: 1 }] })).recent.length === 1, 'usage codec');
  ok(UsageCodec.decode('{"v":1,"ledger":{"day":"x","hourly":[1]}}') === undefined, 'usage codec rejects bad ledger');

  // 内核日志：追加、尾读、按字节偏移（多字节）、轮转后不重复
  ok(utf8Bytes('a中😀') === 1 + 3 + 4, 'utf8 bytes');
  const w = new KernelLogWriter(dir, 100);
  const tail = new KernelLogTail(dir, 2);
  ok(tail.poll().length === 0, 'no file');
  w.append(1, 'info', 'a');
  w.appendAll([{ seq: 1, level: 'warning', msg: '中文 ✓', at: 2 }, { seq: 2, level: 'error', msg: 'c', at: 3 }]);
  const first = tail.poll();
  ok(first.length === 2 && first[0].m === '中文 ✓' && first[1].m === 'c', 'first poll replays last 2 ' + JSON.stringify(first));
  w.append(4, 'info', 'd');
  ok(tail.poll().map((l) => l.m).join() === 'd', 'incremental');
  ok(tail.poll().length === 0, 'nothing new');
  // 半行：读方不消费
  fs.appendFileSync(dir + '/vpn/kernel-log.jsonl', '{"b":100,"n":99');
  ok(tail.poll().length === 0, 'partial line not consumed');
  fs.appendFileSync(dir + '/vpn/kernel-log.jsonl', ',"t":5,"l":"info","m":"tail"}\n');
  ok(tail.poll().map((l) => l.m).join() === 'tail', 'partial line completed');
  // 轮转：写够 > 256 KB
  const big = 'x'.repeat(1000);
  for (let i = 0; i < 300; i++) w.append(10 + i, 'debug', big);
  const sz = fs.statSync(dir + '/vpn/kernel-log.jsonl').size;
  ok(sz < KernelLogWriter.MAX_BYTES, 'rotated ' + sz);
  const after = tail.poll();
  ok(after.length > 0 && after.every((l) => l.n > 99 || l.b > 100) && new Set(after.map((l) => l.n)).size === after.length, 'no dup after rotate');
  const w2 = new KernelLogWriter(dir, 200); // 新的扩展实例
  w2.append(1, 'info', 'boot2');
  ok(tail.poll().map((l) => l.m).join() === 'boot2', 'new boot newer');
  ok(KernelLogCodec.decode('{"b":1}') === undefined && ZmLogs.parse('garbage').seq === 0, 'codecs tolerate junk');

  // 指纹
  ok(configFingerprint('a: 1') === configFingerprint('a: 1') && configFingerprint('a: 1') !== configFingerprint('a: 2'), 'fingerprint');

  // LiveSampler：traffic → live.json / usage.json，zm_logs → 日志，reload 协议（只处理新 seq、本 generation）
  const d2 = fs.mkdtempSync(os.tmpdir() + '/zsmp-');
  let total = 0, logSeq = 0;
  const fakeLogs = [];
  const fm = {
    available: true,
    traffic: () => { total += 1000; return { upBps: 10, downBps: 20, upTotal: total / 2, downTotal: total / 2 }; },
    logs: (since, lvl, limit) => JSON.stringify({ seq: logSeq, lines: fakeLogs.filter((l) => l.seq > since).slice(0, limit) }),
  };
  const store = new LiveStore(d2);
  store.writeReloadRequest({ v: 1, generation: 7, seq: 5, at: 0, onlyIfChanged: false }); // 旧请求：作废
  const smp = new LiveSampler(d2, 7);
  smp.prepare(fm);
  fakeLogs.push({ seq: 1, level: 'info', msg: 'k1', at: 9 }); logSeq = 1;
  const calls = [];
  smp.start(async (only) => { calls.push(only); return only ? { skipped: true } : { skipped: false }; });
  const lt = store.readTraffic();
  ok(lt && lt.generation === 7 && lt.downBps === 20 && lt.upTotal + lt.downTotal === 1000, 'live.json ' + JSON.stringify(lt));
  await sleep(400);
  ok(calls.length === 0, 'stale request ignored');
  store.writeReloadRequest({ v: 1, generation: 6, seq: 6, at: 0, onlyIfChanged: false });
  await sleep(400);
  ok(calls.length === 0, 'other generation ignored');
  store.writeReloadRequest({ v: 1, generation: 7, seq: 7, at: 0, onlyIfChanged: true });
  await sleep(500);
  const rr = store.readReloadResult();
  ok(calls.join() === 'true' && rr && rr.seq === 7 && rr.ok && rr.skipped, 'reload handled ' + JSON.stringify(rr));
  smp.stop();
  const uf = store.readUsage();
  ok(uf && UsageLedger.total(uf.ledger) >= 1000 && uf.recent.length >= 1, 'usage saved on stop');
  ok(store.readTraffic().downBps === 0, 'live zeroed on stop');
  const kl = new KernelLogTail(d2).poll().map((l) => l.m);
  ok(kl.includes('k1') && kl.some((m) => m.startsWith('reload skipped')), 'sampler log lines ' + JSON.stringify(kl));
  ok(ReloadCodec.decodeRequest('{"v":1}') === undefined, 'reload codec');
  fs.rmSync(d2, { recursive: true, force: true });

  // StartIntent.amend：generation 不变，只改热生效字段；断开后不写
  const d3 = fs.mkdtempSync(os.tmpdir() + '/zam-');
  const si = new StartIntentStore(d3);
  ok(si.amend({ mode: 'global' }) === undefined, 'amend without intent');
  si.write({ active: true, auto: false, mode: 'rule', mtu: 1500, ipv6: false, excludedApps: [], allowSimulated: false, tunStack: 'system' });
  const am = si.amend({ mode: 'global', dns: { fakeIp: false, nameservers: ['1.1.1.1'], fallback: [] }, localProxy: { port: 7891, auth: true } });
  ok(am.generation === 1 && si.read().mode === 'global' && si.read().localProxy.port === 7891 && si.read().tunStack === 'system' && si.read().mtu === 1500, 'amend');
  si.deactivate();
  ok(si.amend({ mode: 'rule' }) === undefined && si.read().mode === 'global', 'amend after stop no-op');
  fs.rmSync(d3, { recursive: true, force: true });

  // 凭据：格式、拒绝采样、只读 peek、reset / restore、存不进抛错
  const seq = [0, 255, 224, 1, 223];
  let k = 0;
  const fixed = (n) => { const b = new Uint8Array(n); for (let i = 0; i < n; i++) b[i] = seq[k++ % seq.length]; return b; };
  const g = LocalProxyCredentials.generate(fixed);
  ok(LocalProxyCredentials.isValid(g) && g.startsWith('zephyr:') && !/[0O1lI]/.test(g.slice(7)), 'generate ' + g);
  ok(!LocalProxyCredentials.isValid('zephyr:short') && !LocalProxyCredentials.isValid('zephyr:' + '0'.repeat(24)), 'isValid');
  const mem = { v: undefined, fail: false, read: async function () { if (this.fail) throw new Error('io'); return this.v; }, write: async function (x) { if (this.fail) throw new Error('io'); this.v = x; } };
  const cs = new LocalProxyCredentials(mem);
  ok(await cs.peek() === undefined, 'peek empty');
  const c1 = await cs.get();
  ok(LocalProxyCredentials.isValid(c1) && (await cs.get()) === c1 && (await cs.peek()) === c1, 'get stable');
  const c2 = await cs.reset();
  ok(c2 !== c1 && (await cs.get()) === c2, 'reset');
  await cs.restore(c1);
  ok((await cs.get()) === c1, 'restore');
  mem.fail = true;
  ok(await cs.peek() === undefined, 'peek read failure → undefined');
  ok(await cs.reset().then(() => false, () => true), 'write failure throws');
  // 真机后端（Asset 替身）
  const dev = LocalProxyCredentials.device();
  const d1 = await dev.get();
  ok(LocalProxyCredentials.isValid(d1) && (await LocalProxyCredentials.device().peek()) === d1, 'asset backend shared across instances');
  ok((await dev.reset()) !== d1, 'asset update');

  // LiveNames / PendingReload
  ok(LiveNames.idOf('日本 01') === LiveNames.idOf('日本 01') && LiveNames.idOf('a') < 0n && LiveNames.idOf('a') !== LiveNames.idOf('b'), 'idOf');
  ok(LiveNames.regionOf('🇯🇵 Tokyo 01') === 'JP' && LiveNames.regionOf('SUS-01') === 'UN' && LiveNames.regionOf('US-01') === 'US' && LiveNames.regionOf('x') === 'UN', 'regionOf');
  const pr = new PendingReload();
  ok(pr.take(false) === undefined, 'nothing queued');
  pr.add(true); pr.add(true);
  ok(pr.take(false) === true && pr.take(false) === undefined, 'merged onlyIfChanged');
  pr.add(true); pr.add(false);
  ok(pr.take(false) === false, 'any forced → forced');

  // TcpPinger：并发上限 32、顺序、失败记 -1
  let inFlight = 0, peak = 0;
  const probe = async (host) => { inFlight++; peak = Math.max(peak, inFlight); await sleep(5); inFlight--; if (host === 'bad') throw new Error('x'); return 12; };
  const targets = Array.from({ length: 80 }, (_, i) => ({ id: BigInt(i), host: i === 3 ? 'bad' : 'h', port: 1 }));
  const res = await TcpPinger.pingAll(targets, probe);
  ok(res.length === 80 && res[3].ms === -1 && res[4].ms === 12 && res[79].id === 79n && peak <= 32, 'tcp pool peak ' + peak);
  ok(TcpPinger.isIpLiteral('1.2.3.4') && TcpPinger.isIpLiteral('::1') && !TcpPinger.isIpLiteral('a.example') && !TcpPinger.isIpLiteral('1.2.3'), 'ip literal');
  ok((await TcpPinger.probe('127.0.0.1', 1, 100)) === -1, 'probe failure → -1');

  // 地理数据 / TUN 结论
  ok(BundledGeodata.missing(['GeoSite.dat', 'geoip.metadb', '.x', 'a/b'], (n) => n === 'GeoSite.dat').join() === 'geoip.metadb', 'geodata missing');
  ok(!BundledGeodata.allPresent([], dir), 'allPresent empty');
  const snap = ['GeoSite.dat', 'geoip.metadb'];
  ok(BundledGeodata.timeoutFor([], () => true) === -1, 'geodata timeout: no snapshot → default');
  ok(BundledGeodata.timeoutFor(snap, (n) => snap.includes(n)) === -1, 'geodata timeout: snapshot only → keep download (ASN.mmdb / GeoIP.dat missing)');
  ok(BundledGeodata.timeoutFor(snap, (n) => n !== 'ASN.mmdb') === -1, 'geodata timeout: ASN missing → default');
  ok(BundledGeodata.timeoutFor(snap, () => true) === 0, 'geodata timeout: everything local → 0');
  ok(TunStartCheck.outcome(['x', '[TUN] Tun adapter listening at: utun']) === '' && TunStartCheck.outcome(['Start TUN listening error: boom']) === 'boom' && TunStartCheck.outcome(['x']) === undefined, 'tun verdict');

  // NativeTunBridge.reload：未运行、配置没变跳过、zm_reload 失败、生成配置失败
  const d4 = fs.mkdtempSync(os.tmpdir() + '/zbr-');
  let reloads = 0;
  const km = { available: true, setMemoryLimit() {}, start: async () => undefined, reload: async (c) => { reloads++; return c.includes('bad') ? 'boom' : undefined; }, stop() {}, freeOSMemory() {}, logs: () => '{"seq":0,"lines":[]}' };
  const br = new NativeTunBridge(km, d4, async () => 'cfg-1');
  ok((await br.reload(async () => 'x', false)).error === 'not running', 'reload before start');
  ok((await br.start(5)) === undefined && br.running, 'bridge start');
  ok((await br.reload(async () => 'cfg-1', true)).skipped && reloads === 0, 'unchanged → skipped');
  const r2 = await br.reload(async () => 'cfg-2', true);
  ok(!r2.skipped && r2.error === undefined && reloads === 1, 'changed → reloaded');
  ok((await br.reload(async () => 'cfg-2', true)).skipped, 'new fingerprint kept');
  ok((await br.reload(async () => 'bad', false)).error === 'boom', 'zm_reload failure');
  const r4b = await br.reload(async () => { throw new Error('Io: No space left on device'); }, false);
  ok(r4b.configError !== undefined && r4b.error.includes('No space'), 'config failure carried');
  br.stop();
  fs.rmSync(d4, { recursive: true, force: true });
} finally {
  fs.rmSync(dir, { recursive: true, force: true });
}
console.log(bad ? 'live FAILED' : 'live ok');
if (bad) process.exit(1);
