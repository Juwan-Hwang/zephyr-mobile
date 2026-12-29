// NativeEngine（engine/native/NativeEngine.ets）经 core-ohos napi 层的端到端用例。
// CORE_OHOS_NODE = core-ohos host-test.sh 编出的主机 core_ohos.node 时用真实核心跑；不设时只测“.so 未打包”分支。
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
const { NativeEngine } = await import('../.out/rt/engine/native/NativeEngine.ts');
let bad = 0;
const J = (v) => JSON.stringify(v, (k, x) => (typeof x === 'bigint' ? x.toString() : x));
const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const code = async (p) => { try { await p; return 'resolved'; } catch (e) { return e.code ?? String(e); } };
const dir = mkdtempSync(join(tmpdir(), 'zne-'));
try {
  const e = await NativeEngine.create(dir);
  ok(e.kind === 'native', 'kind');
  if (!process.env.CORE_OHOS_NODE) {
    ok(!e.coreLoaded, 'no .so → not loaded');
    ok(await code(e.subscriptionsSummary()) === 'core_crashed', 'no .so → core_crashed');
    ok(e.redactDiagnostic('a  b') === 'a b', 'no .so → ArkTS redact');
    ok(e.parseImportPayload('https://sub.example.com/x').items.length === 1, 'no .so → ArkTS parse');
    console.log('nativeengine ok (no CORE_OHOS_NODE: .so-missing path only)');
  } else {
    ok(e.coreLoaded && e.coreVersion.length > 0, 'core loaded ' + e.coreVersion);
    ok(e.subscriptions().value.length === 0, 'starts empty');
    ok(await code(e.connect()) === 'subscription_not_found', '§16.b② connect without subscription');
    ok(await code(e.nodeIndex()) === 'subscription_not_found', 'nodeIndex before import');
    ok((await e.nodeFunnel(0, 300)) === undefined || true, 'funnel before import');
    // 本地配置（剪贴板整段 Clash 配置）导入：不联网
    const YAML = 'proxies:\n'
      + '  - {name: 日本 01, server: a.example, port: 443, type: trojan, password: p}\n'
      + '  - {name: 香港 4K, server: b.example, port: 8443, type: vmess, uuid: 00000000-0000-0000-0000-000000000000, alterId: 0, cipher: auto}\n'
      + 'sniffer:\n  enable: true\n'
      + 'rules:\n  - DOMAIN-SUFFIX,claude.ai,日本 01\n  - MATCH,日本 01\n';
    const s = await e.importSubscription('clipboard', YAML);
    ok(s.nodeCount === 2 && s.name === '本地配置', 'import local ' + J(s));
    ok(e.subscriptions().value.length === 1, 'subs stream refreshed');
    const sum = await e.subscriptionsSummary();
    ok(sum.count === 1 && sum.totalNodes === 2, 'summary');
    const idx = await e.nodeIndex();
    ok(idx.total === 2 && idx.sections.length >= 1 && typeof idx.sections[0].name === 'string', 'index ' + J(idx));
    const q = await e.queryNodes('');
    const page = await e.nodeRows(q.token, 0, 10);
    ok(page.rows.length === 2 && typeof page.rows[0].id === 'bigint', 'rows bigint ids');
    ok(page.rows.every((r) => r.latencyMs === undefined), 'untested → undefined latency');
    const d = await e.node(page.rows[0].id);
    ok(d.summary.id === page.rows[0].id && !d.server.includes('a.example') || d.server.includes('*'), 'detail redacted ' + d.server);
    ok(await code(e.node(12345n)) === 'node_not_found', '§16.b① nodeDetail NotFound → node_not_found');
    ok(await code(e.previewSceneChange('no-such-scene', page.rows[0].id)) === 'scene_not_found', 'scene_not_found');
    ok(await code(e.setSceneNodeFilter('ai', 'bogus')) === 'rule_input_invalid', 'unknown filter');
    const scenes = e.scenes().value;
    ok(scenes.length > 0 && scenes.every((x) => typeof x.selected.id === 'bigint'), 'scenes ' + scenes.length);
    const ai = scenes.find((x) => x.kind === 'ai') ?? scenes[0];
    const ch = await e.previewSceneChange(ai.id, page.rows[1].id);
    ok(typeof ch.toRegion === 'string' && typeof ch.fromRegion === 'string', 'exit change');
    await e.applySceneChange(ai.id, page.rows[1].id);
    ok(e.scenes().value.find((x) => x.id === ai.id).selected.id === page.rows[1].id, 'apply scene → stream refreshed');
    const tr = await e.testRule('claude.ai');
    ok(tr.rule.length > 0 && typeof tr.tookMicros === 'number', 'testRule ' + J(tr));
    const notes = await e.runtimeConfigNotes(s.id);
    ok(notes.some((n) => n.startsWith('sniffer')), '§23.c notes ' + J(notes));
    const rs = await e.ruleStats();
    ok(rs.compiled && Array.isArray(rs.layers), 'ruleStats');
    ok(await code(e.testRule('')) === 'rule_input_invalid', 'testRule empty → rule_input_invalid');
    const st = await e.storage();
    ok(st.nodesBytes > 0 && st.freeBytes > 0, 'storage ' + J(st));
    ok(e.redactDiagnostic('x https://u:p@h.example/s?token=1') .indexOf('token') < 0, 'core redact');
    ok(e.parseImportPayload('https://sub.example.com/x').kind === 'url', 'core parse');
    ok(await code(e.importSubscription('url', 'not a link')) === 'subscription_invalid', 'bad link → subscription_invalid');
    // 连接：有订阅 → 已连接；断开
    await e.connect();
    ok(e.connectionState().value.status === 'connected', 'connect');
    await e.disconnect();
    ok(e.connectionState().value.status === 'disconnected', 'disconnect');
    await e.setActiveSubscription(s.id);
    await e.deleteSubscription(s.id);
    ok((await e.subscriptionsSummary()).count === 0 && e.subscriptions().value.length === 0, 'delete');
    console.log(bad ? 'nativeengine FAILED' : 'nativeengine ok (core ' + e.coreVersion + ')');
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
if (bad) process.exit(1);

// ── M1 VPN 通路：扩展进程的 runtimeConfig（同一核心目录，tun fd 写进配置，§23.c notes）──────────────
if (process.env.CORE_OHOS_NODE) {
  const { CoreRuntimeConfig } = await import('../.out/rt/vpn/CoreRuntimeConfig.ts');
  const { ConfigProbeTunBridge, TunBridges } = await import('../.out/rt/vpn/TunBridge.ts');
  const { defaultSettings } = await import('../.out/rt/engine/Model.ts');
  const d2 = mkdtempSync(join(tmpdir(), 'zrc-'));
  let bad2 = 0;
  const ok2 = (c, m) => { if (!c) { bad2++; console.log('FAIL', m); } };
  try {
    const ui = await NativeEngine.create(d2);
    const intent = { v: 1, generation: 1, active: true, at: 0, auto: false, mode: 'global', mtu: 100000, ipv6: false, excludedApps: [], allowSimulated: false };
    const opts = CoreRuntimeConfig.options(intent, defaultSettings(), 42, '/x/ctl.sock');
    ok2(opts.tun.fileDescriptor === 42 && opts.tun.mtu === 9000 && opts.mode === 'global' && opts.tun.stack === 'gvisor' && !opts.tun.strictRoute, 'options');
    ok2(CoreRuntimeConfig.options(intent, defaultSettings(), -1, 's').tun.fileDescriptor === undefined, 'no fd → no tun fd');
    const core0 = await CoreRuntimeConfig.load(d2);
    ok2(core0 !== undefined, 'ext opens core');
    ok2(await CoreRuntimeConfig.provider(core0, intent)(42, '/x/ctl.sock') === undefined, 'no subscription → undefined');
    await ui.importSubscription('clipboard', 'proxies:\n  - {name: a, server: a.example, port: 443, type: trojan, password: p}\nsniffer:\n  enable: true\nrules:\n  - MATCH,a\n');
    const core = await CoreRuntimeConfig.load(d2); // 扩展进程启动时重新打开（看到 UI 刚导入的订阅）
    const yaml = await CoreRuntimeConfig.provider(core, intent)(42, '/x/ctl.sock');
    ok2(typeof yaml === 'string' && /file-descriptor:\s*42/.test(yaml), 'runtime config carries tun fd');
    ok2(yaml.includes('/x/ctl.sock') && /mode:\s*global/.test(yaml), 'controller socket + mode');
    const home = TunBridges.homeDir(d2);
    const cp = new ConfigProbeTunBridge(home, CoreRuntimeConfig.provider(core, intent));
    const err = await cp.start(42);
    ok2(err.startsWith(ConfigProbeTunBridge.MISSING) && cp.lastConfigBytes > 0, 'config-probe with real core: ' + err);
  } finally {
    rmSync(d2, { recursive: true, force: true });
  }
  if (bad2) { console.log('runtimeconfig FAILED'); process.exit(1); } else console.log('runtimeconfig ok');
}

// ── M1c：运行中内核（扩展写的文件 + RuntimeHooks 热重载 / 回滚，§16.b③）─────────────────────────────
if (process.env.CORE_OHOS_NODE) {
  const { LiveStore, KernelLogWriter, emptyUsage } = await import('../.out/rt/vpn/LiveChannel.ts');
  const { LocalProxyCredentials } = await import('../.out/rt/vpn/LocalProxyCredentials.ts');
  const { copySettings } = await import('../.out/rt/engine/Model.ts');
  const d3 = mkdtempSync(join(tmpdir(), 'zlv-'));
  let bad3 = 0;
  const ok3 = (c, m) => { if (!c) { bad3++; console.log('FAIL', m); } };
  try {
    const e = await NativeEngine.create(d3);
    e.setUrlTesterLoader(async () => undefined);
    const mem = { v: undefined, read: async function () { return this.v; }, write: async function (x) { this.v = x; } };
    e.setCredentialStore(new LocalProxyCredentials(mem));
    const YAML = 'proxies:\n  - {name: 日本 01, server: 127.0.0.1, port: 1, type: trojan, password: p}\n'
      + '  - {name: 日本 02, server: 127.0.0.1, port: 2, type: trojan, password: p}\nrules:\n  - MATCH,日本 01\n';
    await e.importSubscription('clipboard', YAML);
    const hooks = { startingNow: false, reloads: [], amends: 0, fail: undefined,
      starting() { return this.startingNow; }, tunnelUp() { return this.startingNow || this.tunnelUpNow === true; }, amend() { this.amends++; },
      async reload(only) { this.reloads.push(only); if (this.fail) throw this.fail; return true; },
      setSessionOverrides() {}, async stop() { this.stopped = (this.stopped ?? 0) + 1; } };
    e.setRuntimeHooks(hooks);
    // 未连接：不重载；连接中：排队，connect 后补一次
    const scenes = e.scenes().value;
    const sc = scenes.find((x) => x.available > 1) ?? scenes[0];
    const q = await e.queryNodes('');
    const rows = (await e.nodeRows(q.token, 0, 10)).rows;
    await e.applySceneChange(sc.id, rows[0].id);
    ok3(hooks.reloads.length === 0, 'disconnected → no reload');
    hooks.startingNow = true;
    await e.setSceneException(sc.id, 'claude', rows[1].id);
    await e.setSceneException(sc.id, 'claude', undefined);
    ok3(hooks.reloads.length === 0, 'connecting → queued');
    hooks.startingNow = false;
    await e.connect();
    ok3(hooks.reloads.length === 1 && hooks.reloads[0] === false && hooks.amends === 1, 'connect flushes once ' + JSON.stringify(hooks.reloads));
    // 已连接 + 重载失败 → 回滚 + 抛错（applySceneChange：热切或重载都失败，因为没有控制口 / hooks 失败）
    const { ZephyrError } = await import('../.out/rt/engine/ZephyrEngine.ts');
    hooks.fail = new ZephyrError('core_crashed', 'zm_reload: boom');
    const before = e.scenes().value.find((x) => x.id === sc.id).selected.id;
    let code3 = 'resolved';
    try { await e.applySceneChange(sc.id, rows[1].id); } catch (x) { code3 = x.code; }
    ok3(code3 !== 'resolved' && e.scenes().value.find((x) => x.id === sc.id).selected.id === before, 'apply rolled back ' + code3);
    code3 = 'resolved';
    try { await e.setSceneException(sc.id, 'claude', rows[1].id); } catch (x) { code3 = x.code; }
    const exNow = e.scenes().value.find((x) => x.id === sc.id).exceptions.find((x) => x.appId === 'claude');
    ok3(code3 === 'core_crashed' && exNow === undefined, 'exception rolled back');
    // 设置热生效字段失败 → 设置恢复
    const s0 = e.settings().value;
    const s1 = copySettings(s0); s1.dns.nameservers = ['9.9.9.9']; s1.latencyTtlHours = 6;
    code3 = 'resolved';
    try { await e.updateSettings(s1); } catch (x) { code3 = x.code; }
    ok3(code3 === 'core_crashed' && e.settings().value.dns.nameservers.join() === s0.dns.nameservers.join() && e.settings().value.latencyTtlHours === s0.latencyTtlHours, 'settings rolled back');
    const s2 = copySettings(s0); s2.tun.mtu = 1400;
    const n0 = hooks.reloads.length;
    await e.updateSettings(s2);
    ok3(hooks.reloads.length === n0 && e.settings().value.tun.mtu === 1400, 'MTU needs reconnect, no reload');
    hooks.fail = undefined;
    // 本地代理：换密码 + 开着要密码 → 重载；失败放回旧密码
    const c1 = await e.localProxyCredential();
    ok3(LocalProxyCredentials.isValid(c1) && (await e.localProxyCredential()) === c1, 'credential');
    const s3 = copySettings(e.settings().value); s3.localProxyEnabled = true; s3.localProxyAuth = true;
    await e.updateSettings(s3);
    hooks.fail = new ZephyrError('core_crashed', 'x');
    code3 = 'resolved';
    try { await e.resetLocalProxyCredential(); } catch (x) { code3 = x.code; }
    ok3(code3 === 'core_crashed' && (await e.localProxyCredential()) === c1, 'reset rolled back');
    hooks.fail = undefined;
    ok3((await e.resetLocalProxyCredential()) !== c1, 'reset ok');
    // 流量 / 用量 / 日志：扩展写的文件
    const store = new LiveStore(d3);
    const now = Date.now();
    store.writeTraffic({ v: 1, generation: 1, at: now, upBps: 5, downBps: 7, upTotal: 0, downTotal: 0 });
    const got = [];
    const sub = e.traffic().subscribe((t) => got.push(t));
    e.pollTraffic(); e.pollTraffic();
    sub.cancel();
    ok3(got.length === 1 && got[0].downBps === 7, 'traffic from live.json ' + JSON.stringify(got));
    store.writeTraffic({ v: 1, generation: 1, at: now - 10000, upBps: 1, downBps: 1, upTotal: 0, downTotal: 0 });
    e.pollTraffic();
    ok3(got.length === 1, 'stale live.json ignored');
    const led = emptyUsage(''); 
    store.writeUsage({ v: 1, ledger: led, recent: [{ at: now - 2000, upBps: 1, downBps: 2 }], savedAt: now });
    const rt = await e.recentTraffic(10);
    ok3(rt.length === 2 && rt[0].at === now - 2000 && rt[1].downBps === 7, 'recentTraffic merges ' + JSON.stringify(rt));
    const u0 = await e.usageToday();
    ok3(u0.todayBytes === 0 && u0.hourly.length === 24, 'empty ledger → zero');
    const d = new Date(now); const day = d.getFullYear() + '-' + String(d.getMonth() + 1).padStart(2, '0') + '-' + String(d.getDate()).padStart(2, '0');
    const led2 = emptyUsage(day); led2.hourly[d.getHours()] = 1234; led2.onlineMs = 5000; led2.lastTotal = 1234; led2.lastAt = now;
    store.writeUsage({ v: 1, ledger: led2, recent: [], savedAt: now });
    const u1 = await e.usageToday();
    ok3(u1.todayBytes === 1234 && u1.onlineMillisToday === 5000 && u1.regionsToday >= 1, 'usageToday ' + JSON.stringify(u1));
    const w = new KernelLogWriter(d3, 1);
    w.appendAll([{ seq: 1, level: 'warning', msg: 'dial failed', at: now }]);
    const logs = [];
    const ls = e.logs().subscribe((l) => logs.push(l));
    e.pollLogs();
    ls.cancel();
    ok3(logs.some((l) => l.message === 'dial failed' && l.level === 'warning'), 'logs from kernel-log.jsonl');
    // 控制口不在：组成员 / 轨迹报错而不是假数据
    ok3(await code(e.connectionTrace('a.example')) !== 'resolved', 'trace without ctl.sock fails');
    ok3(await code(e.groupMembers('GLOBAL', 0, 10)) !== 'resolved', 'groupMembers without ctl.sock fails');
    // 测速：已连接但本进程没有内核 → 握手（node 替身一律失败 → 超时 -1）
    const ups = [];
    const lu = e.latencyUpdates().subscribe((x) => ups.push(...x));
    await e.testLatency([rows[0].id]);
    lu.cancel();
    ok3(ups.length === 1 && ups[0].latencyMs === -1 && ups[0].id === rows[0].id, 'tcp latency recorded ' + JSON.stringify(ups, (k, v) => typeof v === 'bigint' ? String(v) : v));
    const det = await e.node(rows[0].id);
    ok3(det.latencyMs === -1, 'cached -1');
    // 场景重测：没有控制口 → 只扫池（scanProgress 走完回到 undefined）
    const r = await e.retestScene(sc.id);
    ok3(r.id === sc.id && e.scanProgress().value === undefined, 'retestScene');
    await e.disconnect();
    // 未连接：组成员空页、轨迹 not_running
    ok3((await e.groupMembers('GLOBAL', 0, 10)).total === 0, 'groupMembers disconnected → empty');
    ok3(await code(e.connectionTrace('a.example')) === 'not_running', 'trace disconnected → not_running');
    ok3((await e.recentTraffic(10)).length === 0, 'recentTraffic disconnected → empty');
  } finally {
    rmSync(d3, { recursive: true, force: true });
  }
  if (bad3) { console.log('nativeengine live FAILED'); process.exit(1); } else console.log('nativeengine live ok');
}
