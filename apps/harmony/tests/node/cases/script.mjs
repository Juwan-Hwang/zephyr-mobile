// 契约 §26 订阅覆写脚本：纯逻辑（类别解析 / 保存失败提示 / 跳过卡片行）、错误映射（§26.e）、Mock 不支持、
// NativeEngine 用替身核心跑 setOverrideScript（成功 / 清除 / 失败不重载 / 运行中重载失败 → undoOverrideScript 回滚）。
import { mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
const { NativeEngine } = await import('../.out/rt/engine/native/NativeEngine.ts');
const { MockEngine } = await import('../.out/rt/engine/MockEngine.ts');
const { CoreErrors, CoreCall } = await import('../.out/rt/engine/CoreErrors.ts');
const { OverrideScripts, OverrideSaveFailure, ErrorCode } = await import('../.out/rt/engine/Model.ts');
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
}

// ── NativeEngine + 替身核心 ───────────────────────────────────────────────
function fakeCore() {
  const st = { script: null, status: null, prev: null, calls: [], fail: undefined };
  return {
    st,
    setLatencyTtlHours() {},
    subscriptions() { return [{ id: 's1', name: 'one', url: 'https://1.1.1.1/a', nodeCount: 1, autoUpdateHours: 6, updatedAt: 0 }]; },
    scenes() { return []; },
    globalNode() { return null; },
    overrideScript(id) { if (id !== 's1') throw new Error('SubscriptionNotFound: ' + id); return st.script; },
    overrideScriptStatus(id) { return st.status; },
    async setOverrideScript(id, src) {
      st.calls.push('set ' + (src === undefined || src === null ? 'null' : src));
      if (st.fail) throw new Error(st.fail);
      st.prev = { script: st.script, status: st.status };
      st.script = src ?? null;
      st.status = src ? { ok: true, logs: [{ level: 'info', message: 'hi' }], ignoredKeys: ['dns'], durationMs: 3, nodeCount: 7, message: 'm' } : null;
      return st.status;
    },
    async undoOverrideScript(id) { st.calls.push('undo'); st.script = st.prev.script; st.status = st.prev.status; },
  };
}
function hooks() {
  return { startingNow: false, reloads: [], amends: [], fail: undefined,
    starting() { return this.startingNow; }, amend(s, mode) { this.amends.push(mode); },
    async reload(only) { this.reloads.push(only); if (this.fail) throw this.fail; return true; },
    setSessionOverrides() {}, async stop() {} };
}
const bindings = (supported) => ({
  version: () => 'fake', mihomoClient: () => ({ async setMode() {}, async selectInGroup() {} }), redactDiagnostic: (t) => t,
  fetchTarget: () => ({ host: 'x', port: 443, https: true, userEnteredPrivate: false }), isPublicFetchAddress: () => true,
  parseImportPayload: () => { throw new Error('unused'); },
  overrideScriptSupported: () => { if (supported === 'throw') throw new Error('no export'); return supported; },
});
const dir = mkdtempSync(join(tmpdir(), 'zscript-'));
try {
  const make = (supported = true) => {
    const core = fakeCore(); const h = hooks();
    const e = NativeEngine.withCore(bindings(supported), core, dir);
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
} finally {
  rmSync(dir, { recursive: true, force: true });
}
console.log(bad ? 'FAILED ' + bad : 'script ok'); process.exit(bad ? 1 : 0);
