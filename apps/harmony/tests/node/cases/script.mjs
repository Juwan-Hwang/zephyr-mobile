// 契约 §26 订阅覆写脚本：纯逻辑（类别解析 / 保存失败提示 / 跳过卡片行）、错误映射（§26.e）、Mock 不支持、
// NativeEngine 用替身核心跑 setOverrideScript（成功 / 清除 / 失败不重载 / 运行中重载失败 → undoOverrideScript 回滚）。
// §26.g 试运行：testFailure / testLines / testKind / testDiff / saveNeedsTest，NativeEngine.testOverrideScript 的样本
// （导入 / 更新时核心收下后记下；没有就走一次正常更新、用装进核心的正文；核心拒收不缓存；本地配置 → LOCAL_NO_SAMPLE，
// 编辑器据此直接保存；删除订阅清掉），脚本失败不抛，Mock 不支持；EditorEpoch（取消作废待保存）；run.message = null 不抛。
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
const { NativeEngine } = await import('../.out/rt/engine/native/NativeEngine.ts');
const { MockEngine } = await import('../.out/rt/engine/MockEngine.ts');
const { CoreErrors, CoreCall } = await import('../.out/rt/engine/CoreErrors.ts');
const { OverrideScripts, OverrideSaveFailure, OverrideTestFailure, ErrorCode, EditorEpoch } = await import('../.out/rt/engine/Model.ts');
const { ScriptSamples } = await import('../.out/rt/engine/native/ScriptSamples.ts');
import { existsSync, readFileSync } from 'node:fs';
let bad = 0;
const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const code = async (p) => { try { await p; return 'resolved'; } catch (e) { return e.code ?? String(e); } };

// ── 纯逻辑 ───────────────────────────────────────────────────────────────
ok(OverrideScripts.kindFromMessage('Invalid: override_invalid: syntax: Unexpected token') === 'syntax', 'kind behind Invalid:');
ok(OverrideScripts.kindFromMessage('override_invalid:bad_return') === 'bad_return', 'kind without text');
ok(OverrideScripts.kindFromMessage('override_invalid: nope: x') === undefined && OverrideScripts.kindFromMessage('Io: x') === undefined
  && OverrideScripts.kindFromMessage(undefined) === undefined, 'no kind');
ok(OverrideScripts.saveFailure(ErrorCode.OVERRIDE_INVALID, 'override_invalid: timeout: t') === OverrideSaveFailure.KIND, 'save: kind');
ok(OverrideScripts.saveFailure(ErrorCode.OVERRIDE_INVALID, 'override_invalid') === OverrideSaveFailure.GENERIC, 'save: kind unreadable');
ok(OverrideScripts.saveFailure(ErrorCode.CORE_CRASHED, 'zm_reload') === OverrideSaveFailure.RELOAD, 'save: reload failed');
ok(OverrideScripts.saveFailure(ErrorCode.INTERNAL, '') === OverrideSaveFailure.GENERIC, 'save: other');
ok(OverrideScripts.normalized('  \n') === undefined && OverrideScripts.normalized(undefined) === undefined && OverrideScripts.normalized(' a ') === ' a ', 'normalized');
const logs = [];
for (let i = 0; i < 8; i++) logs.push({ level: i % 2 ? 'warn' : 'info', message: 'w' + i });
logs.push({ level: 'error', message: 'e' }, { level: 'debug', message: 'd' });
const lines = OverrideScripts.problemLines({ ok: false, logs, ignoredKeys: [], durationMs: 0, nodeCount: 0 });
ok(lines.length === 5 && lines[4].message === 'e' && lines[0].message === 'w1', 'problem lines: last 5 warn/error ' + lines.map((l) => l.message));
ok(OverrideScripts.PLACEHOLDER.startsWith('function main(config)'), 'placeholder');

// ── §26.g 试运行纯逻辑（同 Android testErrorText / TestRunCard）─────────────
for (const c of [ErrorCode.SUBSCRIPTION_INVALID, ErrorCode.SUBSCRIPTION_FETCH_FAILED, ErrorCode.NETWORK_UNAVAILABLE, ErrorCode.SUBSCRIPTION_NOT_FOUND]) {
  ok(OverrideScripts.testFailure(c, '') === OverrideTestFailure.NO_SAMPLE, 'test: no sample for ' + c);
}
ok(OverrideScripts.testFailure(ErrorCode.OVERRIDE_INVALID, 'override_invalid: unsupported: no script engine') === OverrideTestFailure.KIND, 'test: kind');
ok(OverrideScripts.testFailure(ErrorCode.OVERRIDE_INVALID, 'override_invalid') === OverrideTestFailure.GENERIC, 'test: kind unreadable');
ok(OverrideScripts.testFailure(ErrorCode.CORE_CRASHED, 'x') === OverrideTestFailure.GENERIC, 'test: other');
const many = []; for (let i = 0; i < 25; i++) many.push({ level: i === 24 ? 'error' : 'info', message: 'l' + i });
const tl = OverrideScripts.testLines({ ok: true, logs: many, ignoredKeys: [], durationMs: 0, nodeCount: 0 });
ok(tl.length === 20 && tl[0].message === 'l5' && tl[19].message === 'l24', 'test lines: last 20, all levels');
ok(OverrideScripts.isProblem({ level: 'warn', message: '' }) && OverrideScripts.isProblem({ level: 'error', message: '' })
  && !OverrideScripts.isProblem({ level: 'info', message: '' }), 'problem levels');
ok(OverrideScripts.testKind({ ok: false, logs: [], ignoredKeys: [], durationMs: 0, nodeCount: 0 }) === 'runtime'
  && OverrideScripts.testKind({ ok: false, error: 'timeout', logs: [], ignoredKeys: [], durationMs: 0, nodeCount: 0 }) === 'timeout', 'test kind fallback runtime');
const dd = { addedNodes: 1, removedNodes: 2, ruleChanges: 3, overridesKept: true, scenesRetested: false };
ok(OverrideScripts.testDiff({ ok: true, diff: dd, logs: [], ignoredKeys: [], durationMs: 0, nodeCount: 0 }) === dd
  && OverrideScripts.testDiff({ ok: false, diff: dd, logs: [], ignoredKeys: [], durationMs: 0, nodeCount: 0 }) === undefined, 'diff only when ok');
ok(OverrideScripts.saveNeedsTest('function main(c){return c}') && !OverrideScripts.saveNeedsTest('  \n') && !OverrideScripts.saveNeedsTest(''), 'save: test unless blank');
ok(ScriptSamples.fileName('a/b:c') === 'a_b_c.yaml' && ScriptSamples.fileName('s1') === 's1.yaml', 'sample file name sanitised');

// ── §26.e 错误映射 ────────────────────────────────────────────────────────
const map = (m, call) => CoreErrors.from(new Error(m), call).code;
ok(map('Invalid: override_invalid: syntax: x', CoreCall.SET_OVERRIDE_SCRIPT) === 'override_invalid', 'set Invalid override_invalid');
ok(map('Invalid: something else', CoreCall.SET_OVERRIDE_SCRIPT) === 'internal', 'set Invalid other → internal');
ok(map('SubscriptionNotFound: s9', CoreCall.SET_OVERRIDE_SCRIPT) === 'subscription_not_found', 'set not found');
ok(map('Io: No space left on device (os error 28)', CoreCall.SET_OVERRIDE_SCRIPT) === 'storage_full', 'set io full');
ok(map('SubscriptionInvalid: bad', CoreCall.TEST_OVERRIDE_SCRIPT) === 'subscription_invalid', 'test sample invalid');
ok(map('Invalid: override_invalid: syntax: x', CoreCall.OTHER) === 'internal', 'other call stays internal');

// ── Mock：不支持，入口隐藏 ────────────────────────────────────────────────
{
  const m = new MockEngine();
  ok(m.overrideScriptSupported() === false, 'mock unsupported');
  ok(await m.overrideScript('nebula') === undefined && await m.overrideScriptStatus('nebula') === undefined, 'mock none');
  ok(await code(m.setOverrideScript('nebula', 'x')) === 'override_invalid', 'mock set → override_invalid');
  ok(await code(m.testOverrideScript('nebula', 'x')) === 'override_invalid', 'mock test → override_invalid');
}

// ── NativeEngine + 替身核心 ───────────────────────────────────────────────
function fakeCore() {
  const st = { script: null, status: null, prev: null, calls: [], fail: undefined, tests: [], testFail: undefined,
    subs: [{ id: 's1', name: 'one', url: 'https://1.1.1.1/a', nodeCount: 1, autoUpdateHours: 6, updatedAt: 0 },
      { id: 'local', name: 'file', url: undefined, nodeCount: 1, autoUpdateHours: 0, updatedAt: 0 }] };
  return {
    st,
    setLatencyTtlHours() {},
    subscriptions() { return st.subs.map((x) => ({ ...x })); },
    subscriptionFetchUrl(id) { const x = st.subs.find((v) => v.id === id); if (!x) throw new Error('SubscriptionNotFound: ' + id); return x.url ?? null; },
    async updateSubscription(id, fetched) { st.calls.push('update ' + id); if (st.updateFail) throw new Error(st.updateFail); return { addedNodes: 0, removedNodes: 0, ruleChanges: 0, overridesKept: true, scenesRetested: false }; },
    async importSubscription(name, url, fetched) { const x = { id: 's3', name, url, nodeCount: 1, autoUpdateHours: 6, updatedAt: 0 }; st.subs.push(x); return x; },
    async deleteSubscription(id) { st.subs = st.subs.filter((v) => v.id !== id); },
    async testOverrideScript(src, sample) {
      st.tests.push({ src, sample });
      if (st.testFail) throw new Error(st.testFail);
      if (src.includes('throw')) return { ok: false, error: 'runtime', message: 'Error: x', logs: [{ level: 'error', message: 'x' }], ignoredKeys: [], durationMs: 2, nodeCount: 0 };
      return { ok: true, logs: [{ level: 'info', message: 'hi' }], ignoredKeys: ['dns'], durationMs: 4, nodeCount: 9, message: 'ok',
        diff: { addedNodes: 2, removedNodes: 1, ruleChanges: 5, overridesKept: true, scenesRetested: false }, outputYaml: 'proxies: []' };
    },
    scenes() { return []; },
    globalNode() { return null; },
    overrideScript(id) { if (id !== 's1') throw new Error('SubscriptionNotFound: ' + id); return st.script; },
    overrideScriptStatus(id) { return st.status; },
    async setOverrideScript(id, src) {
      st.calls.push('set ' + (src === undefined || src === null ? 'null' : src));
      if (st.fail) throw new Error(st.fail);
      st.prev = { script: st.script, status: st.status };
      st.script = src ?? null;
      st.status = src ? { ok: true, logs: [{ level: 'info', message: 'hi' }], ignoredKeys: ['dns'], durationMs: 3, nodeCount: 7, message: st.nullMessage ? null : 'm' } : null;
      return st.status;
    },
    async undoOverrideScript(id) { st.calls.push('undo'); st.script = st.prev.script; st.status = st.prev.status; },
  };
}
function hooks() {
  return { startingNow: false, reloads: [], amends: [], fail: undefined,
    starting() { return this.startingNow; }, tunnelUp() { return this.startingNow; }, amend(s, mode) { this.amends.push(mode); },
    async reload(only) { this.reloads.push(only); if (this.fail) throw this.fail; return true; },
    setSessionOverrides() {}, async stop() {} };
}
const bindings = (supported) => ({
  version: () => 'fake', mihomoClient: () => ({ async setMode() {}, async selectInGroup() {} }), redactDiagnostic: (t) => { if (typeof t !== 'string') throw new TypeError('redact: not a string'); return t; },
  fetchTarget: () => ({ host: 'x', port: 443, https: true, userEnteredPrivate: false }), isPublicFetchAddress: () => true,
  parseImportPayload: () => { throw new Error('unused'); },
  overrideScriptSupported: () => { if (supported === 'throw') throw new Error('no export'); return supported; },
});
const dir = mkdtempSync(join(tmpdir(), 'zscript-'));
try {
  const fetches = [];
  const transport = async (url) => { fetches.push(url); return { responseCode: 200, result: 'BODY ' + url, header: {} }; };
  const make = (supported = true) => {
    const core = fakeCore(); const h = hooks();
    const e = NativeEngine.withCore(bindings(supported), core, dir);
    e.setFetchTransport(transport);
    e.setUrlTesterLoader(async () => ({ version: () => 'v' }));
    e.setRuntimeHooks(h);
    return { core, h, e };
  };
  ok(make(true).e.overrideScriptSupported() === true, 'native supported');
  ok(make(false).e.overrideScriptSupported() === false && make('throw').e.overrideScriptSupported() === false, 'native unsupported / old .so');
  {
    const { core, h, e } = make();
    ok(await e.overrideScript('s1') === undefined && await e.overrideScriptStatus('s1') === undefined, 'none yet');
    const r = await e.setOverrideScript('s1', 'function main(c){return c}');
    ok(r.ok && r.nodeCount === 7 && r.ignoredKeys[0] === 'dns' && r.logs[0].message === 'hi', 'set → run');
    ok(h.reloads.length === 0, 'not connected → no reload');
    ok(await e.overrideScript('s1') === 'function main(c){return c}' && (await e.overrideScriptStatus('s1')).ok, 'saved');
    ok(await e.setOverrideScript('s1', '   ') === undefined && core.st.calls.at(-1) === 'set null', 'blank clears (null to core)');
    ok(await code(e.overrideScript('s9')) === 'subscription_not_found', 'unknown sub read → subscription_not_found');
  }
  {
    const { core, h, e } = make();
    core.st.fail = 'Invalid: override_invalid: syntax: Unexpected token';
    ok(await code(e.setOverrideScript('s1', 'main(')) === 'override_invalid', 'failing script → override_invalid');
    ok(h.reloads.length === 0 && h.amends.length === 0, 'failing script: no reload');
  }
  {
    const { core, h, e } = make();
    await e.connect();
    await e.setOverrideScript('s1', 'a');
    ok(h.reloads.length === 1 && h.reloads[0] === true, 'connected → reload only if changed');
    h.fail = Object.assign(new Error('zm_reload: boom'), {});
    const c = await code(e.setOverrideScript('s1', 'b'));
    ok(c !== 'resolved', 'reload failure propagates ' + c);
    ok(core.st.calls.at(-1) === 'undo' && core.st.script === 'a', 'reload failure → undoOverrideScript, old script back');
  }
  {
    const { h, e } = make();
    h.startingNow = true;
    await e.setOverrideScript('s1', 'a');
    ok(h.reloads.length === 0, 'starting → queued, not reloaded now');
  }
  // ── §26.g testOverrideScript：样本 ─────────────────────────────────────────
  {
    const { core, h, e } = make();
    fetches.length = 0;
    const r = await e.testOverrideScript('s1', 'function main(c){return c}');
    ok(fetches.length === 1 && core.st.tests[0].sample === 'BODY https://1.1.1.1/a' && core.st.tests[0].src === 'function main(c){return c}', 'no sample → fetched once ' + fetches);
    ok(core.st.calls.includes('update s1'), 'no sample → installed through updateSubscription (preview = installed body)');
    ok(r.ok && r.nodeCount === 9 && r.diff.addedNodes === 2 && r.diff.removedNodes === 1 && r.diff.ruleChanges === 5 && r.ignoredKeys[0] === 'dns' && r.durationMs === 4, 'test run mapped (diff included)');
    ok(readFileSync(join(dir, 'script-samples', 's1.yaml'), 'utf8') === 'BODY https://1.1.1.1/a', 'fetched sample kept');
    await e.testOverrideScript('s1', 'x');
    ok(fetches.length === 1 && core.st.tests[1].sample === 'BODY https://1.1.1.1/a', 'second run uses cached sample');
    ok(h.reloads.length === 0 && core.st.calls.filter((c) => c.startsWith('set')).length === 0, 'test run saves no script, not connected → no reload');
    const f = await e.testOverrideScript('s1', 'throw 1');
    ok(f.ok === false && f.error === 'runtime' && f.diff === undefined && f.logs[0].level === 'error', 'failing script → ok=false, not thrown');
    ok(await code(e.testOverrideScript('local', 'x')) === 'subscription_invalid', 'local profile without sample → subscription_invalid');
    {
      let msg = '';
      try { await e.testOverrideScript('local', 'x'); } catch (err) { msg = err.message; }
      ok(msg === OverrideScripts.LOCAL_NO_SAMPLE && OverrideScripts.saveWithoutTest(ErrorCode.SUBSCRIPTION_INVALID, msg),
        'local profile without sample → editor saves directly ' + msg);
      ok(!OverrideScripts.saveWithoutTest(ErrorCode.SUBSCRIPTION_FETCH_FAILED, 'x') && !OverrideScripts.saveWithoutTest(ErrorCode.SUBSCRIPTION_INVALID, 'local profile'),
        'other no-sample failures do not skip the preview');
    }
    ok(OverrideScripts.testFailure(ErrorCode.SUBSCRIPTION_INVALID, '') === OverrideTestFailure.NO_SAMPLE, 'local → no-sample text');
    core.st.testFail = 'SubscriptionInvalid: not yaml';
    ok(await code(e.testOverrideScript('s1', 'x')) === 'subscription_invalid', 'invalid sample → subscription_invalid');
    core.st.testFail = undefined;
    // 更新：记下新正文
    await e.updateSubscription('s1');
    ok(readFileSync(join(dir, 'script-samples', 's1.yaml'), 'utf8') === 'BODY https://1.1.1.1/a' && fetches.length === 2, 'update rewrites sample');
    // 导入：记下正文
    await e.importItem('url', { name: 'n', url: 'https://1.1.1.1/c', autoUpdateHours: 6 });
    ok(readFileSync(join(dir, 'script-samples', 's3.yaml'), 'utf8') === 'BODY https://1.1.1.1/c', 'import writes sample');
    await e.deleteSubscription('s3');
    ok(!existsSync(join(dir, 'script-samples', 's3.yaml')), 'delete removes sample');
  }
  {
    // 核心拒收拉到的正文（CodeAnt #388：先缓存后校验）：抛错、不缓存，下次再拉
    rmSync(join(dir, 'script-samples'), { recursive: true, force: true });
    const { core, e } = make();
    fetches.length = 0;
    core.st.updateFail = 'SubscriptionInvalid: not yaml';
    ok(await code(e.testOverrideScript('s1', 'x')) === 'subscription_invalid' && core.st.tests.length === 0, 'rejected body → thrown, script not run');
    ok(!existsSync(join(dir, 'script-samples', 's1.yaml')), 'rejected body not cached');
    core.st.updateFail = undefined;
    ok((await e.testOverrideScript('s1', 'x')).ok && fetches.length === 2, 'next run fetches again');
  }
  {
    // CodeAnt #388：setOverrideScript 的 run.message = null（核心没有说明）不抛
    const { core, e } = make();
    core.st.nullMessage = true;
    const r = await e.setOverrideScript('s1', 'function main(c){return c}');
    ok(r !== undefined && r.ok && (r.message === null || r.message === undefined), 'null message → result returned');
  }
  // ── EditorEpoch：取消后试运行的回调不再保存 ────────────────────────────────
  {
    const ep = new EditorEpoch();
    const t1 = ep.begin();
    ok(ep.isCurrent(t1), 'ticket current');
    ep.cancel();
    ok(!ep.isCurrent(t1), 'cancel invalidates pending ticket');
    const t2 = ep.begin();
    ok(ep.isCurrent(t2) && !ep.isCurrent(t1), 'new ticket after cancel');
    ep.begin();
    ok(!ep.isCurrent(t2), 'newer op supersedes');
  }
  {
    // 已连接、没有回环 mixed 端口：没有缓存样本时不直连，报 subscription_fetch_failed（UI：无法载入订阅）
    rmSync(join(dir, 'script-samples'), { recursive: true, force: true });
    const { e } = make();
    fetches.length = 0;
    await e.connect();
    const c = await code(e.testOverrideScript('s1', 'x'));
    ok(c === 'subscription_fetch_failed' && fetches.length === 0, 'connected without mixed port → no direct sample fetch ' + c);
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
console.log(bad ? 'FAILED ' + bad : 'script ok'); process.exit(bad ? 1 : 0);
