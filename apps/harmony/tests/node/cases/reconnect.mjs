// M3 被杀重连：Reconnect.ets 的存活判断 / 冷却 15·30·60 s / 预算 / 永久失败 / 看门狗延迟；意图 onDemand；心跳过期。
import fs from 'node:fs';
import os from 'node:os';
const R = await import('../.out/rt/vpn/Reconnect.ts');
const { StartIntentStore, VpnStatusStore, VpnPhase } = await import('../.out/rt/vpn/StartIntent.ts');
const { VpnController } = await import('../.out/rt/vpn/VpnController.ts');
const { WatchdogWork, WATCHDOG_CHAIN_ID, WATCHDOG_REPEAT_ID, WATCHDOG_ABILITY_NAME } = await import('../.out/rt/vpn/WatchdogWork.ts');
const { ReconnectPolicy: P, ReconnectAction: A, Liveness: L, emptyReconnectState, ReconnectStore } = R;
let bad = 0; const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };

const T = 1_000_000_000;
const intent = (o = {}) => ({ v: 1, generation: 5, active: true, at: T - 600_000, auto: false, mode: 'rule', mtu: 1500, ipv6: false,
  excludedApps: [], allowSimulated: false, onDemand: true, ...o });
const status = (o = {}) => ({ v: 1, generation: 5, phase: VpnPhase.RUNNING, simulated: false, at: T - 5_000, ...o });
const empty = emptyReconnectState();

// liveness
ok(P.liveness(undefined, status(), empty, T) === L.STOPPED, 'no intent → stopped');
ok(P.liveness(intent({ active: false }), status(), empty, T) === L.STOPPED, 'user disconnected → stopped');
ok(P.liveness(intent({ onDemand: false }), status({ phase: VpnPhase.IDLE }), empty, T) === L.STOPPED, 'onDemand off → stopped');
ok(P.liveness(intent({ onDemand: undefined }), status({ phase: VpnPhase.IDLE }), empty, T) === L.DEAD, 'onDemand missing = on');
ok(P.liveness(intent(), status(), empty, T) === L.ALIVE, 'fresh heartbeat alive');
ok(P.liveness(intent(), status({ at: T - R.STALE_MS - 1 }), empty, T) === L.DEAD, 'stale heartbeat → dead (killed, no onDestroy)');
ok(P.liveness(intent(), status({ phase: VpnPhase.IDLE, destroyedAt: T - 1000 }), empty, T) === L.DEAD, 'idle while active → dead (system stop)');
ok(P.liveness(intent(), status({ phase: VpnPhase.STARTING, at: T - 10_000 }), empty, T) === L.STARTING, 'starting grace');
ok(P.liveness(intent(), status({ phase: VpnPhase.STARTING, at: T - 70_000 }), empty, T) === L.DEAD, 'starting too long → dead');
ok(P.liveness(intent({ at: T - 1000, generation: 6 }), status(), empty, T) === L.STARTING, 'new intent not yet reported → starting');
ok(P.liveness(intent({ generation: 6 }), status(), empty, T) === L.DEAD, 'old intent never reported → dead');
const failed = status({ phase: VpnPhase.FAILED, errorCode: 'core_crashed', errorMessage: 'boom' });
ok(P.liveness(intent(), failed, empty, T) === L.GAVE_UP, 'manual connect failure (not in sequence) → gave up');
const inSeq = { ...empty, failures: 1, lastAttemptAt: T - 20_000, windowStart: T - 20_000, windowCount: 1 };
ok(P.liveness(intent(), failed, inSeq, T) === L.DEAD, 'failure during reconnect sequence → retry');
ok(P.liveness(intent(), status({ phase: VpnPhase.FAILED, errorCode: 'core_crashed', errorMessage: 'geodata missing: GeoIP' }), inSeq, T) === L.GAVE_UP, 'geodata missing permanent');
for (const c of ['subscription_not_found', 'subscription_invalid', 'kernel_unsupported', 'kernel_unavailable', 'vpn_permission_denied']) {
  ok(P.liveness(intent(), status({ phase: VpnPhase.FAILED, errorCode: c }), inSeq, T) === L.GAVE_UP, 'permanent ' + c);
}

// cooldown 0 → 15 → 30 → 60 → 60
let st = empty, now = T;
ok(P.waitMs(st, now) === 0, 'first attempt immediate');
const waits = [];
for (let i = 0; i < 4; i++) { st = P.recordAttempt(st, now, 'ui'); waits.push(P.waitMs(st, now)); now += P.waitMs(st, now); }
ok(JSON.stringify(waits) === '[15000,30000,60000,60000]', 'cooldown 15/30/60/60: ' + waits);
ok(st.failures === 4 && st.windowCount === 4 && st.by === 'ui', 'counts');
st = P.recordAttempt(st, now, 'watchdog'); // 5th in window
const w = P.waitMs(st, now);
ok(w === st.windowStart + R.RECONNECT_WINDOW_MS - now && w > 60_000, 'budget exhausted waits for window: ' + w);
const later = P.recordAttempt(st, st.windowStart + R.RECONNECT_WINDOW_MS + 1, 'watchdog');
ok(later.windowCount === 1 && later.windowStart > st.windowStart, 'new window after expiry');

// decide
let d = P.decide(intent(), status({ phase: VpnPhase.IDLE }), empty, T);
ok(d.action === A.RESTART && d.liveness === L.DEAD, 'decide restart');
ok(P.watchdogDelay(d) === 120_000, 'watchdog re-checks 2 min after restart');
d = P.decide(intent(), status({ phase: VpnPhase.IDLE }), inSeq, T);
ok(d.action === A.RESTART && d.waitMs === 0, 'cooldown (15 s) already over → restart');
const inSeq2 = { ...inSeq, lastAttemptAt: T - 5_000 };
d = P.decide(intent(), status({ phase: VpnPhase.IDLE }), inSeq2, T);
ok(d.action === A.WAIT && d.waitMs === 10_000 && P.watchdogDelay(d) === 60_000, 'wait 10s; watchdog min 1 min');
d = P.decide(intent({ active: false }), status(), inSeq, T);
ok(d.action === A.STOP, 'stop when user disconnected');
d = P.decide(intent(), status(), { ...inSeq, lastAttemptAt: T - R.STABLE_MS }, T);
ok(d.action === A.NONE && d.state.failures === 0 && d.state.windowCount === 1, 'stable → failures cleared, window kept');
ok(P.watchdogDelay(d) === 600_000, 'healthy watchdog 10 min');
d = P.decide(intent(), status(), { ...inSeq, lastAttemptAt: T - 10_000 }, T);
ok(d.action === A.NONE && d.state.failures === 1, 'not yet stable');
ok(P.decide(intent(), status(), empty, T).state === empty, 'unchanged state is same object (no write)');

// codec / store
ok(P.decode('garbage').failures === 0 && P.decode(undefined).v === 1 && P.decode('{"v":1,"failures":-1,"lastAttemptAt":0,"windowStart":0,"windowCount":0}').failures === 0, 'decode lenient');
const rt = P.decode(P.encode(st));
ok(rt.failures === st.failures && rt.windowStart === st.windowStart && rt.by === 'watchdog', 'roundtrip');
const dir = fs.mkdtempSync(os.tmpdir() + '/rc-');
const store = new ReconnectStore(dir);
ok(store.read().failures === 0, 'store empty');
store.write(st); ok(store.read().failures === st.failures, 'store write');
store.reset(); ok(store.read().failures === 0, 'store reset');

// intent onDemand
const si = new StartIntentStore(dir);
ok(si.setOnDemand(false) === false, 'no intent → setOnDemand no-op');
const a = si.write({ active: true, auto: false, mode: 'rule', mtu: 1500, ipv6: false, excludedApps: [], allowSimulated: false, onDemand: true });
ok(a.onDemand === true && si.read().onDemand === true, 'intent onDemand stored');
ok(si.setOnDemand(false) === true && si.read().onDemand === false && si.read().generation === a.generation, 'setOnDemand keeps generation');
ok(si.setOnDemand(false) === false, 'same value no write');
ok(StartIntentStore.decode(JSON.stringify({ ...a, onDemand: undefined })).onDemand === true, 'old intent → onDemand on');
const am = si.amend({ mode: 'global' });
ok(am.onDemand === false, 'amend without onDemand keeps it');
ok(si.amend({ mode: 'rule', onDemand: true }).onDemand === true, 'amend sets onDemand');
ok(si.deactivate().onDemand === true && !si.read().active, 'deactivate keeps onDemand');

// heartbeat staleness → effective idle
const run = status({ at: T - R.STALE_MS - 5 });
const eff = VpnController.effective(run, T);
ok(eff.phase === VpnPhase.IDLE && eff.generation === 5, 'stale running → idle');
ok(VpnController.effective(status(), T).phase === VpnPhase.RUNNING, 'fresh running stays');
ok(VpnController.effective(status({ phase: VpnPhase.FAILED, at: 0 }), T).phase === VpnPhase.FAILED, 'failed untouched');
// status at is the heartbeat
const ss = new VpnStatusStore(dir);
const before = Date.now();
ok(ss.write(5, VpnPhase.RUNNING, false).at >= before, 'status write stamps at');

// watchdog work infos (relative earliestStartTime, F34-1)
const calls = globalThis.__bgCalls; calls.length = 0;
WatchdogWork.register('com.juwanh.zephyr');
const starts = calls.filter((c) => c.fn === 'startWork').map((c) => c.arg);
ok(starts.length === 2 && starts[0].workId === WATCHDOG_REPEAT_ID && starts[0].isRepeat && starts[0].repeatCycleTime >= 7_200_000, 'repeat ≥ 2h');
ok(starts[1].workId === WATCHDOG_CHAIN_ID && !starts[1].isRepeat && starts[1].earliestStartTime === 600_000 && starts[1].abilityName === WATCHDOG_ABILITY_NAME, 'chain relative 10 min');
ok(calls[0].fn === 'stopWork', 'stop before start (9700004)');
calls.length = 0;
WatchdogWork.scheduleChain('b', 12_345.6);
ok(calls[1].arg.earliestStartTime === 12_345 && calls[1].arg.earliestStartTime < 1e9, 'relative ms, not timestamp');
calls.length = 0;
WatchdogWork.unregister('b');
ok(calls.length === 2 && calls.every((c) => c.fn === 'stopWork'), 'unregister stops both');

console.log(bad ? `reconnect FAILED ${bad}` : 'reconnect OK');
if (bad) process.exit(1);
