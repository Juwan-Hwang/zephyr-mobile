// NativeEngine 平台层逻辑（HeyDeer #367 修复 + §29.c 后台自动更新）：用 JS 替身核心 / 控制口 / 订阅请求跑，不需要 core_ohos.node。
// 覆盖：连接中改模式 / 选择连上后补上、离线选的全局出口连上后 selectInGroup、场景回滚恢复原来源、删除生效订阅重载 /
// 删光停隧道、设置回放不改写订阅间隔、已连接拉取走回环 mixed 端口（无端口不直连）、UA、30 s 总截止、§29.c 重载条件、调度器。
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
const { NativeEngine } = await import('../.out/rt/engine/native/NativeEngine.ts');
const { SubscriptionFetch } = await import('../.out/rt/engine/native/SubscriptionFetch.ts');
const { SubscriptionAutoUpdate, AutoUpdateSkip } = await import('../.out/rt/app/SubscriptionAutoUpdate.ts');
const { LocalProxyCredentials } = await import('../.out/rt/vpn/LocalProxyCredentials.ts');
const { copySettings, defaultSettings } = await import('../.out/rt/engine/Model.ts');
const { StateStream } = await import('../.out/rt/engine/Stream.ts');
let bad = 0;
const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const code = async (p) => { try { await p; return 'resolved'; } catch (e) { return e.code ?? String(e); } };

const row = (id, name) => ({ id, name, region: 'JP', city: '', carrier: '', tag: '', protocol: 'trojan', multiplier: 1 });
const ROWS = { 1: row(1n, 'A'), 2: row(2n, 'B'), 3: row(3n, 'C') };

function fakeCore() {
  const st = {
    subs: [{ id: 's1', name: 'one', url: 'https://1.1.1.1/a', nodeCount: 1, autoUpdateHours: 6, updatedAt: 0 },
      { id: 's2', name: 'two', url: 'https://1.1.1.1/b', nodeCount: 1, autoUpdateHours: 24, updatedAt: 0 }],
    scene: { id: 'ai', kind: 'ai', name: 'AI', available: 3, selected: 1n, source: 'auto', standby: [2n], group: 'Zephyr-AI' },
    global: undefined, due: [], diffs: {}, calls: [], ttl: 0
  };
  const core = {
    st,
    setLatencyTtlHours(h) { st.ttl = h; },
    subscriptions() { return st.subs.map((s) => ({ ...s })); },
    scenes() {
      const s = st.scene;
      return [{ id: s.id, kind: s.kind, name: s.name, available: s.available, selected: s.selected === undefined ? undefined : ROWS[Number(s.selected)],
        source: s.source, exceptions: [], services: [], group: s.group, scanQuery: '' }];
    },
    globalNode() { return st.global ?? null; },
    previewGlobalChange(id) { return { toRegion: 'JP', affectedApps: [], unchangedApps: [] }; },
    setGlobalNode(id) { const previous = st.global; st.global = id; st.calls.push('setGlobal ' + id); return { needsReload: false, group: 'GLOBAL', member: ROWS[Number(id)].name, previous }; },
    clearGlobalNode() { const p = st.global; st.global = undefined; return p ?? null; },
    applySceneChange(sid, id) {
      const s = st.scene; const previous = s.selected; const hot = s.selected === id || s.standby.includes(id);
      s.selected = id; s.source = 'manual'; st.calls.push('apply ' + id);
      return { needsReload: !hot, group: s.group, member: ROWS[Number(id)].name, previous };
    },
    clearSceneSelection(sid) { const p = st.scene.selected; st.scene.selected = undefined; st.calls.push('clear'); return p ?? null; },
    setSceneSourceQuiet(sid, src) { st.scene.source = src; st.calls.push('quiet ' + src); },
    setSceneSource(sid, src) {
      st.scene.source = src;
      if (src !== 'auto') return null;
      const a = this.applySceneChange(sid, 2n); st.scene.source = 'auto'; return a;
    },
    async deleteSubscription(id) { st.subs = st.subs.filter((s) => s.id !== id); },
    setSubscriptionAutoUpdate(id, h) { st.calls.push('interval ' + id + '=' + h); const s = st.subs.find((x) => x.id === id); s.autoUpdateHours = h; return s; },
    dueSubscriptions() { return st.due.slice(); },
    subscriptionFetchUrl(id) { return st.subs.find((s) => s.id === id)?.url ?? null; },
    async updateSubscription(id, fetched) {
      st.calls.push('update ' + id);
      const d = st.diffs[id] ?? {};
      return { addedNodes: 0, removedNodes: 0, ruleChanges: 0, overridesKept: true, scenesRetested: false, ...d };
    },
  };
  return core;
}

function fakeBindings(client) {
  return {
    version: () => 'fake',
    mihomoClient: () => client,
    redactDiagnostic: (t) => t,
    fetchTarget: (url) => ({ host: url.replace(/^https?:\/\/([^/]+).*$/, '$1'), port: 443, https: true, userEnteredPrivate: false }),
    isPublicFetchAddress: () => true,
    parseImportPayload: () => { throw new Error('unused'); },
  };
}

function fakeClient() {
  return { calls: [], failSelect: false,
    async setMode(m) { this.calls.push('mode ' + m); },
    async selectInGroup(g, m) { if (this.failSelect) throw new Error('NotFound: ' + m); this.calls.push('select ' + g + '=' + m); } };
}

function hooks() {
  return { startingNow: false, reloads: [], amends: [], stopped: 0, fail: undefined,
    starting() { return this.startingNow; }, tunnelUp() { return this.startingNow || this.tunnelUpNow === true; }, amend(s, mode) { this.amends.push(mode); },
    async reload(only) { this.reloads.push(only); if (this.fail) throw this.fail; return true; },
    setSessionOverrides() {}, async stop() { this.stopped++; } };
}

const dir = mkdtempSync(join(tmpdir(), 'znf-'));
try {
  const transportCalls = [];
  const transport = async (url, ua, proxy, connectMs, totalMs) => {
    transportCalls.push({ url, ua, proxy, connectMs, totalMs });
    return { responseCode: 200, result: 'proxies: []', header: { 'subscription-userinfo': 'upload=1' } };
  };
  const make = () => {
    const core = fakeCore(); const client = fakeClient(); const h = hooks();
    const e = NativeEngine.withCore(fakeBindings(client), core, dir);
    e.setUrlTesterLoader(async () => ({ version: () => 'v1.19.35' }));
    e.setFetchTransport(transport);
    const mem = { v: 'zephyr:abcdefghijkmnpqrstuvwxyz', read: async function () { return this.v; }, write: async function (x) { this.v = x; } };
    e.setCredentialStore(new LocalProxyCredentials(mem));
    e.setRuntimeHooks(h);
    return { core, client, h, e };
  };

  // ── 连接中改模式：改写意图，连上后 setMode 一次 ───────────────────────────
  {
    const { client, h, e } = make();
    h.startingNow = true;
    await e.setMode('global');
    ok(h.amends.join() === 'global' && e.connectionState().value.mode === 'global', 'mode while starting → intent amended');
    h.startingNow = false;
    await e.connect();
    ok(client.calls.includes('mode global'), 'mode applied after connect ' + client.calls);
  }
  // ── 离线选的全局出口：连上后 selectInGroup("GLOBAL")；失败不显示为当前出口 ───────
  {
    const { core, client, e } = make();
    await e.setGlobalNode(2n);
    ok(client.calls.length === 0, 'offline global: no live select');
    await e.connect();
    ok(client.calls.includes('select GLOBAL=B'), 'global selected after connect ' + client.calls);
    ok(e.connectionState().value.globalNodeId === 2n, 'global shown');
    await e.disconnect();
    client.failSelect = true;
    await e.connect();
    ok(e.connectionState().value.globalNodeId === undefined && core.st.global === 2n, 'failed global select → not shown, still saved');
  }
  // ── 连接中的热切场景选择：连上后补 select ────────────────────────────────
  {
    const { client, h, e } = make();
    h.startingNow = true;
    await e.applySceneChange('ai', 2n);
    h.startingNow = false;
    await e.connect();
    ok(client.calls.includes('select Zephyr-AI=B'), 'queued scene select after connect ' + client.calls);
  }
  // ── 场景回滚：先写回节点，再写回原来源（auto 不被改成 manual）─────────────
  {
    const { core, h, e } = make();
    await e.connect();
    h.fail = new Error('boom');
    const r = await code(e.applySceneChange('ai', 3n)); // 3 不在组里 → 需要重载 → 失败
    ok(r !== 'resolved' && core.st.scene.selected === 1n && core.st.scene.source === 'auto', 'apply rollback keeps auto ' + JSON.stringify(core.st.scene, (k, v) => typeof v === 'bigint' ? String(v) : v));
    ok(core.st.calls.slice(-2).join() === 'apply 1,quiet auto', 'node first, then source ' + core.st.calls);
    h.fail = undefined;
  }
  // ── 首次场景选择失败（原来没有节点）：clearSceneSelection 清回未选，再写回原来源（#380）──
  {
    const { core, h, e } = make();
    core.st.scene.selected = undefined;
    await e.connect();
    h.fail = new Error('boom');
    const r = await code(e.applySceneChange('ai', 3n));
    ok(r !== 'resolved' && core.st.scene.selected === undefined && core.st.scene.source === 'auto', 'first selection rollback → unselected, auto ' + JSON.stringify(core.st.scene, (k, v) => typeof v === 'bigint' ? String(v) : v));
    ok(core.st.calls.slice(-2).join() === 'clear,quiet auto', 'clear first, then source ' + core.st.calls);
    ok(e.scenes().value.every((s) => s.selected.id === -1n), 'scene shown unselected');
    h.fail = undefined;
  }
  // ── 删除：生效订阅 → 重载；非生效 → 不重载；删光 → 断开 + 停扩展 ─────────
  {
    const { h, e } = make();
    await e.connect();
    await e.deleteSubscription('s2');
    ok(h.reloads.length === 0, 'delete inactive → no reload');
    await e.deleteSubscription('s1');
    ok(h.reloads.length === 0 && h.stopped === 1 && e.connectionState().value.status === 'disconnected', 'delete last → stop tunnel');
    const m2 = make();
    await m2.e.connect();
    await m2.e.deleteSubscription('s1');
    ok(m2.h.reloads.join() === 'false', 'delete active → forced reload ' + m2.h.reloads);
  }
  // ── 设置回放不改写订阅间隔；用户改全局值才改写 ─────────────────────────
  {
    const { core, e } = make();
    const s = defaultSettings(); s.autoUpdateHours = 24; s.latencyTtlHours = 6;
    await e.restoreSettings(s);
    ok(!core.st.calls.some((c) => c.startsWith('interval')) && core.st.ttl === 6 && e.settings().value.autoUpdateHours === 24, 'restore: no bulk interval rewrite');
    const s2 = copySettings(s); s2.autoUpdateHours = 3;
    await e.updateSettings(s2);
    ok(core.st.calls.filter((c) => c.startsWith('interval')).length === 2, 'user change rewrites intervals');
  }
  // ── 拉取：未连接直连；已连接经回环端口（带凭据）；没开本地代理 → 不直连 ─────
  {
    const { core, h, e } = make();
    transportCalls.length = 0;
    await e.updateSubscription('s1');
    ok(transportCalls.length === 1 && transportCalls[0].proxy === undefined, 'disconnected → direct');
    ok(transportCalls[0].ua === 'Zephyr/unknown (HarmonyOS unknown) clash.meta mihomo/v1.19.35', 'UA ' + transportCalls[0].ua);
    e.setClientInfo('1.2.0', '5.1.0');
    e.setClientInfo('1.2.0', '5.1.0');
    await e.connect();
    const r = await code(e.updateSubscription('s1'));
    ok(r === 'subscription_fetch_failed' && transportCalls.length === 1, 'connected without mixed port → no direct fetch ' + r);
    const s = copySettings(e.settings().value); s.localProxyEnabled = true; s.localProxyPort = 7899; s.localProxyAuth = true;
    await e.restoreSettings(s);
    await e.updateSubscription('s1');
    const last = transportCalls[transportCalls.length - 1];
    ok(last.proxy && last.proxy.port === 7899 && last.proxy.username === 'zephyr' && last.proxy.password === 'abcdefghijkmnpqrstuvwxyz', 'connected → loopback mixed port with credential ' + JSON.stringify(last.proxy));
    ok(last.ua === 'Zephyr/1.2.0 (HarmonyOS 5.1.0) clash.meta mihomo/v1.19.35', 'UA with versions');
    s.localProxyAuth = false; await e.restoreSettings(s);
    await e.updateSubscription('s1');
    const l2 = transportCalls[transportCalls.length - 1];
    ok(l2.proxy && l2.proxy.username === undefined, 'no-auth port → no credential');
  }
  // ── HeyDeer #367：UI 重启后隧道已在跑（引擎仍是未连接）也不得直连；updateAll 把“断开后更新”抛给 UI ──
  {
    const { h, e } = make();
    transportCalls.length = 0;
    h.tunnelUpNow = true;
    const r1 = await code(e.updateSubscription('s1'));
    ok(r1 === 'subscription_fetch_failed' && transportCalls.length === 0, 'restored RUNNING tunnel → no direct fetch ' + r1);
    const r2 = await code(e.updateAll());
    ok(r2 === 'subscription_fetch_failed' && transportCalls.length === 0, 'updateAll with tunnel up and no port → rejects, no fetch ' + r2);
    h.tunnelUpNow = false;
    await e.updateSubscription('s1');
    ok(transportCalls.length === 1 && transportCalls[0].proxy === undefined, 'tunnel down → direct again');
  }
  // ── §29.c：一批至多一次；isActive && contentChanged → 强制；否则 onlyIfChanged；未连接不重载 ──
  {
    const { core, h, e } = make();
    ok(NativeEngine.activeContentChanged([{ isActive: true, contentChanged: true }]) && !NativeEngine.activeContentChanged([{ isActive: false, contentChanged: true }, { isActive: true, contentChanged: false }]), 'activeContentChanged');
    core.st.due = ['s1', 's2'];
    core.st.diffs = { s1: { isActive: true, contentChanged: false }, s2: { isActive: false, contentChanged: true } };
    let ids = await e.updateDue();
    ok(ids.join() === 's1,s2' && h.reloads.length === 0, 'disconnected → updated, no reload');
    const s = copySettings(e.settings().value); s.localProxyEnabled = true; s.localProxyAuth = false;
    await e.restoreSettings(s);
    await e.connect();
    ids = await e.updateDue();
    ok(ids.length === 2 && h.reloads.join() === 'true', 'connected, no active content change → one onlyIfChanged reload ' + h.reloads);
    core.st.diffs.s1.contentChanged = true;
    h.reloads.length = 0;
    await e.updateDue();
    ok(h.reloads.join() === 'false', 'active content changed → one forced reload ' + h.reloads);
    h.reloads.length = 0;
    core.st.due = [];
    ok((await e.updateDue()).length === 0 && h.reloads.length === 0, 'nothing due → nothing');
    core.st.due = ['s1'];
    h.fail = new Error('reload boom');
    ok((await e.updateDue()).join() === 's1', 'reload failure only logged');
    h.fail = undefined;
    // 已连接但没有回环端口：整批推迟，不拉取
    const s2 = copySettings(s); s2.localProxyEnabled = false; await e.restoreSettings(s2);
    core.st.calls.length = 0; h.reloads.length = 0;
    ok((await e.updateDue()).length === 0 && !core.st.calls.some((c) => c.startsWith('update')), 'connected without port → deferred');
    // updateAll 同一规则
    await e.restoreSettings(s);
    core.st.diffs = { s1: { isActive: true, contentChanged: false }, s2: { isActive: false, contentChanged: false } };
    await e.updateAll();
    ok(h.reloads.join() === 'true', 'updateAll → one onlyIfChanged reload ' + h.reloads);
  }
  // ── §28：设置宽松解码、热生效字段、运行中改动触发重载 ─────────────────────
  {
    const { SettingsCodec } = await import('../.out/rt/engine/SettingsCodec.ts');
    ok(SettingsCodec.decode('{"onDemand":false}').webrtcLeakProtection === false, '§28 old settings → off');
    const w = defaultSettings(); w.webrtcLeakProtection = true;
    ok(SettingsCodec.decode(SettingsCodec.encode(w)).webrtcLeakProtection === true && copySettings(w).webrtcLeakProtection === true, '§28 codec round trip');
    ok(NativeEngine.affectsRuntime(defaultSettings(), w), '§28 affects runtime');
    const { h, e } = make();
    await e.connect();
    await e.updateSettings(w);
    ok(h.reloads.join() === 'false' && h.amends.length === 1, '§28 toggle while connected → amend + reload ' + h.reloads);
  }
  // ── SubscriptionFetch：UA、总截止 30 s（每跳只拿剩余预算）、重定向 ─────────────
  {
    ok(SubscriptionFetch.userAgent(' ', undefined, '') === 'Zephyr/unknown (HarmonyOS unknown) clash.meta mihomo/unknown', 'UA unknowns');
    let t = 0;
    const hops = [];
    const b = fakeBindings(fakeClient());
    const slowRedirect = async (url, ua, proxy, connectMs, totalMs) => {
      hops.push(totalMs); t += 12000;
      return { responseCode: 302, result: '', header: { Location: '/next' + hops.length } };
    };
    const r = await code(SubscriptionFetch.fetch(b, 'https://1.1.1.1/sub', { userAgent: 'x', clock: () => t, transport: slowRedirect }));
    ok(r === 'subscription_fetch_failed' && hops.length === 3 && hops[0] === 30000 && hops[1] === 18000 && hops[2] === 6000, 'one 30 s deadline across hops ' + JSON.stringify(hops) + ' ' + r);
    const hung = SubscriptionFetch.fetch(b, 'https://1.1.1.1/sub', { userAgent: 'x', totalTimeoutMs: 30, transport: () => new Promise(() => {}) });
    ok(await code(hung) === 'subscription_fetch_failed', 'stalled request cut at deadline');
    const seen = [];
    const redir = async (url) => { seen.push(url); return seen.length === 1 ? { responseCode: 301, result: '', header: { location: '?page=2' } } : { responseCode: 200, result: 'ok', header: {} }; };
    const got = await SubscriptionFetch.fetch(b, 'https://1.1.1.1/api/sub', { userAgent: 'x', transport: redir });
    ok(got.body === 'ok' && seen[1] === 'https://1.1.1.1/api/sub?page=2', 'query-only redirect keeps path ' + seen);
  }
  // ── 调度器：节流、单飞、仅 Wi‑Fi、断开后补一次 ─────────────────────────────
  {
    let now = 1000000; let wifi = false; const settings = defaultSettings(); let calls = 0; let release;
    const target = { updateDue: () => { calls++; return new Promise((r) => { release = r; }); } };
    const a = new SubscriptionAutoUpdate(target, { now: () => now, onWifi: () => wifi, settings: () => settings });
    ok(await a.trigger() === AutoUpdateSkip.WIFI_ONLY && calls === 0, 'wifi only');
    wifi = true;
    const p = a.trigger();
    ok(await a.trigger() === AutoUpdateSkip.BUSY, 'single flight');
    release(['s1']);
    ok((await p).join() === 's1', 'ran');
    now += 60000;
    ok(await a.trigger() === AutoUpdateSkip.THROTTLED, 'throttled within 15 min');
    const conn = new StateStream({ status: 'connected', mode: 'rule' });
    a.start(conn);  // start() 立即检查一次（节流中 → 跳过）
    conn.value = { status: 'disconnected', mode: 'rule' };
    await new Promise((r) => setTimeout(r, 0));
    ok(calls === 2, 'disconnect forces a check ' + calls);
    release([]);
    await new Promise((r) => setTimeout(r, 0));
    a.stop();
    settings.updateOnWifiOnly = false; wifi = false; now += SubscriptionAutoUpdate.MIN_GAP_MS;
    const q = a.trigger(); release([]);
    ok(Array.isArray(await q) && calls === 3, 'cellular allowed when not wifi-only');
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
if (bad) { console.log('nativefake FAILED'); process.exit(1); }
console.log('nativefake ok');
