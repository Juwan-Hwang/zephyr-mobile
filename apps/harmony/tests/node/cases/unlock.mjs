// 契约 §24 解锁检测：纯逻辑（合并 / 行 / 原因 / 推断 / 监听应答 / proxyUrl / 取消句柄）、core 记录映射（共享样本
// vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json，snake_case → camelCase），
// NativeEngine 用替身核心 + 替身 libzmihomo 跑 runUnlock（成功记录、部分重跑合并、取消、监听失败、finally 关监听）。
import { existsSync, mkdtempSync, readFileSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
const { NativeEngine } = await import('../.out/rt/engine/native/NativeEngine.ts');
const { MockEngine } = await import('../.out/rt/engine/MockEngine.ts');
const { Unlocks, UnlockTicket, UnlockReason } = await import('../.out/rt/engine/Model.ts');
let bad = 0;
const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const code = async (p) => { try { await p; return 'resolved'; } catch (e) { return e.code ?? String(e); } };

const camel = (s) => s.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
const FIX = join(process.env.REPO, 'vendor/zephyr/crates/unlock/tests/fixtures/contract/check-results.json');
// core-ohos 形状（napi：Option 缺省为 undefined）
const coreFixture = existsSync(FIX) ? JSON.parse(readFileSync(FIX, 'utf8')).map((o) => {
  const r = {};
  for (const [k, v] of Object.entries(o)) { if (k === 'note' || k === 'verification' || v === null) continue; r[camel(k)] = v; }
  return r;
}) : [];

// ── 纯逻辑 ───────────────────────────────────────────────────────────────
const res = (id, extra = {}) => ({ id, name: id.toUpperCase(), category: 'ai', surface: 'web', verdict: 'available', basis: 'service_response',
  evidence: [], elapsedMs: 1, verifiedAt: '2026-12-15', ruleStale: false, ...extra });
const cat = [{ id: 'a', name: 'A', category: 'ai', surface: 'web' }, { id: 'b', name: 'B', category: 'ai', surface: 'web' },
  { id: 'n', name: 'N', category: 'streaming', surface: 'stream' }];
const merged = Unlocks.merge([res('n'), res('x'), res('a', { verdict: 'restricted' })], [res('a'), res('b')], cat);
ok(merged.map((r) => r.id).join() === 'a,b,n,x' && merged[0].verdict === 'available', 'merge: fresh wins, catalog order, unknown last ' + merged.map((r) => r.id));
const rows = Unlocks.rows(cat, [res('b'), res('old')]);
ok(rows.map((r) => r.id).join() === 'a,b,n,old' && rows[0].result === undefined && rows[1].result.id === 'b', 'rows');
ok(Unlocks.inferred(res('a', { basis: 'official_list' })) && Unlocks.inferred(res('a', { basis: 'inferred' })) && !Unlocks.inferred(res('a')), 'inferred');
const R = (verdict, reason) => Unlocks.reason(res('a', { verdict, reason }));
ok(R('partial', 'originals_only') === UnlockReason.ORIGINALS, 'originals');
ok(R('restricted', 'app-unavailable-in-region') === undefined, 'restricted reason stays raw');
ok(R('undetermined', 'timeout') === UnlockReason.TIMEOUT && R('undetermined', 'request timed out') === UnlockReason.TIMEOUT, 'timeout');
ok(R('undetermined', 'google_sorry') === UnlockReason.BLOCKED && R('undetermined', 'cf challenge') === UnlockReason.BLOCKED, 'blocked');
ok(R('undetermined', 'connect refused') === UnlockReason.NETWORK && R('undetermined', 'dns error') === UnlockReason.NETWORK, 'network');
ok(R('undetermined', 'weird') === undefined && R('available', undefined) === undefined, 'no reason');
ok(Unlocks.knownNote('codex_inherits_api') && !Unlocks.knownNote('future_key') && !Unlocks.knownNote(undefined), 'notes');
ok(Unlocks.hasDetails(res('a', { evidence: [{ request: 'r', observed: 'o' }] })) && Unlocks.hasDetails(res('a', { verdict: 'restricted', reason: 'x' }))
  && !Unlocks.hasDetails(res('a')) && !Unlocks.hasDetails(res('a', { noteKey: 'future_key' })), 'hasDetails');
// 行的按钮语义 / 显示·隐藏详情标签（CodeAnt #388）：有结果、不在检测中、有详情才可展开
{
  const d = res('a', { evidence: [{ request: 'r', observed: 'o' }] });
  ok(Unlocks.expandable(d, false) && !Unlocks.expandable(d, true) && !Unlocks.expandable(undefined, false)
    && !Unlocks.expandable(res('a'), false), 'expandable');
}
// copy-3.0 §24 入口（#402）：待定脚注 / 未连接不可检测
ok(Unlocks.hasPending([res('a'), res('b', { verdict: 'undetermined' })]) && !Unlocks.hasPending([res('a'), res('b', { verdict: 'partial' })])
  && !Unlocks.hasPending([]), 'hasPending');
ok(Unlocks.canRun(true, false) && !Unlocks.canRun(false, false) && !Unlocks.canRun(true, true), 'canRun');
const why = [];
ok(Unlocks.listener('{"error":"too many listeners"}', why) === undefined && why[0] === 'too many listeners', 'listener error');
ok(Unlocks.listener('{"id":"1","port":0,"user":"u","pass":"p"}') === undefined && Unlocks.listener('nope') === undefined, 'listener bad');
const l = Unlocks.listener('{"id":"7","port":40001,"user":"u@x","pass":"p:w"}');
ok(l && l.port === 40001 && Unlocks.proxyUrl(l) === 'socks5h://u%40x:p%3Aw@127.0.0.1:40001', 'proxyUrl ' + (l && Unlocks.proxyUrl(l)));
{
  const t = new UnlockTicket(); let n = 0;
  t.onCancel(() => n++); t.cancel(); t.cancel(); t.onCancel(() => n++);
  ok(t.cancelled && n === 2, 'ticket: once, late hook runs now');
}

// ── 共享样本映射（core → 平台 → core 往返）───────────────────────────────
if (coreFixture.length) {
  const mapped = coreFixture.map((r) => NativeEngine.unlockResult(r));
  ok(mapped.length === 5 && mapped[0].verdict === 'available' && mapped[0].region === 'JP' && mapped[0].evidence.length === 2, 'fixture map');
  ok(mapped.some((r) => r.verdict === 'partial' && Unlocks.reason(r) === UnlockReason.ORIGINALS), 'fixture partial originals');
  const back = mapped.map((r) => NativeEngine.coreUnlockResult(r));
  ok(JSON.stringify(back) === JSON.stringify(coreFixture.map((r) => ({ id: r.id, name: r.name, category: r.category, surface: r.surface,
    verdict: r.verdict, basis: r.basis, region: r.region, reason: r.reason, noteKey: r.noteKey, evidence: r.evidence, elapsedMs: r.elapsedMs,
    verifiedAt: r.verifiedAt, ruleStale: r.ruleStale }))), 'fixture round trip');
} else {
  console.log('unlock: vendor/zephyr fixture missing, mapping test skipped');
}

// ── Mock：不提供 ─────────────────────────────────────────────────────────
{
  const m = new MockEngine();
  ok(await m.unlockAvailable() === false && (await m.unlockCatalog()).length === 0, 'mock unavailable');
}

// ── NativeEngine + 替身 ──────────────────────────────────────────────────
const CAT = [{ id: 'openai_api', name: 'OpenAI API', category: 'ai', surface: 'api' }, { id: 'claude', name: 'Claude', category: 'ai', surface: 'web' },
  { id: 'netflix', name: 'Netflix', category: 'streaming', surface: 'stream' }];
function fakeCore() {
  const st = { saved: new Map(), calls: [] };
  return { st, setLatencyTtlHours() {}, subscriptions() { return []; }, scenes() { return []; }, globalNode() { return null; },
    unlockProbeDefinition(id) { if (id === 9n) throw new Error('NotFound: node 9'); st.calls.push('def ' + id); return '[{"name":"' + id + '"}]'; },
    recordUnlock(id, results, now) { st.calls.push('record ' + id + ' ' + results.map((r) => r.id).join('+')); st.saved.set(id, results); },
    unlockResults(id, maxAge) { st.calls.push('results ' + maxAge); return st.saved.get(id) ?? []; } };
}
function fakeRunner(behaviour) {
  return { cancelled: false, cancel() { this.cancelled = true; this.wake?.(); },
    run(url, ids, per) {
      this.args = { url, ids, per };
      if (behaviour === 'hang') return new Promise((_, rej) => { this.wake = () => rej(new Error('Cancelled')); });
      const pick = ids.length ? CAT.filter((s) => ids.includes(s.id)) : CAT;
      return Promise.resolve(pick.map((s) => ({ ...s, verdict: 'available', basis: 'service_response', evidence: [], elapsedMs: 5, verifiedAt: '2026-12-15', ruleStale: false })));
    } };
}
function fakeMihomo(answer = '{"id":"L1","port":41000,"user":"u","pass":"p"}') {
  return { available: true, opened: [], closed: [], probeSupported() { return true; },
    probeOpen(def, idle) { this.opened.push([def, idle]); return answer; }, probeClose(id) { this.closed.push(id); return true; },
    version() { return 'v'; } };
}
const dir = mkdtempSync(join(tmpdir(), 'zunlock-'));
try {
  const make = (opts = {}) => {
    const core = fakeCore(); const m = opts.mihomo ?? fakeMihomo(); const runners = [];
    const bindings = { version: () => 'fake', mihomoClient: () => ({}), redactDiagnostic: (t) => t, fetchTarget: () => ({}), isPublicFetchAddress: () => true,
      parseImportPayload: () => { throw new Error('unused'); }, overrideScriptSupported: () => false,
      unlockCatalog: () => (opts.noUnlock ? undefined : CAT), unlockRunner: () => { const r = fakeRunner(opts.runner); runners.push(r); return r; } };
    const e = NativeEngine.withCore(bindings, core, dir);
    e.setUrlTesterLoader(async () => opts.noMihomo ? undefined : m);
    return { core, m, e, runners };
  };
  ok(await make().e.unlockAvailable() === true, 'available');
  ok(await make({ noUnlock: true }).e.unlockAvailable() === false, '.so without unlock → unavailable');
  ok(await make({ noMihomo: true }).e.unlockAvailable() === false, 'no libzmihomo → unavailable');
  ok(await make({ mihomo: { ...fakeMihomo(), probeSupported: () => false } }).e.unlockAvailable() === false, 'old libzmihomo → unavailable');
  ok((await make().e.unlockCatalog()).map((s) => s.id).join() === 'openai_api,claude,netflix', 'catalog');
  {
    const { core, m, e, runners } = make();
    const t = new UnlockTicket();
    const out = await e.runUnlock(5n, [], t);
    ok(out.length === 3 && runners[0].args.url === 'socks5h://u:p@127.0.0.1:41000' && runners[0].args.per === 0, 'run: proxy url');
    ok(m.opened[0][1] === 60000 && m.closed.join() === 'L1', 'listener opened with idle 60 s and closed');
    ok(core.st.calls.includes('record 5 openai_api+claude+netflix'), 'recorded ' + core.st.calls);
    ok((await e.unlockResults(5n)).length === 3 && core.st.calls.includes('results ' + Unlocks.MAX_AGE_MS), 'results with max age');
    // 部分重跑：先并入旧结果再记
    core.st.saved.set(5n, core.st.saved.get(5n).map((r) => r.id === 'netflix' ? { ...r, verdict: 'restricted' } : r));
    const part = await e.runUnlock(5n, ['claude'], new UnlockTicket());
    ok(part.map((r) => r.id).join() === 'openai_api,claude,netflix' && part[2].verdict === 'restricted', 'partial merged with saved');
  }
  {
    const { core, m, e, runners } = make({ runner: 'hang' });
    const t = new UnlockTicket();
    const p = e.runUnlock(6n, [], t);
    await new Promise((r) => setTimeout(r, 10));
    t.cancel();
    ok(await code(p) === 'cancelled', 'cancel → cancelled');
    ok(runners[0].cancelled && m.closed.join() === 'L1' && !core.st.calls.some((c) => c.startsWith('record')), 'cancel: runner cancelled, listener closed, nothing saved');
  }
  {
    const { m, e } = make({ mihomo: fakeMihomo('{"error":"limit"}') });
    ok(await code(e.runUnlock(5n, [], new UnlockTicket())) === 'internal' && m.closed.length === 0, 'listener error → internal');
  }
  {
    const { e } = make();
    ok(await code(e.runUnlock(9n, [], new UnlockTicket())) === 'node_not_found', 'unknown node → node_not_found');
    ok(await code(e.runUnlock(-3n, [], new UnlockTicket())) === 'node_not_found', 'running member → node_not_found');
    ok((await e.unlockResults(-3n)).length === 0, 'negative id → []');
  }
  {
    const { e } = make({ noMihomo: true });
    ok(await code(e.runUnlock(5n, [], new UnlockTicket())) === 'internal', 'no listener → internal');
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
console.log(bad ? 'FAILED ' + bad : 'unlock ok'); process.exit(bad ? 1 : 0);
