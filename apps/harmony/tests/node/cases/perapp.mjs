// M3 分应用代理：PerAppProxy 校验 / 编解码 / 生效名单；意图 allowedApps；VpnConfig trusted / blocked。
import fs from 'node:fs';
import os from 'node:os';
const { PerAppProxy: P, PerAppMode: M, PerAppAddResult: R, defaultPerApp, PER_APP_MAX } = await import('../.out/rt/app/PerAppProxy.ts');
const { StartIntentStore } = await import('../.out/rt/vpn/StartIntent.ts');
const { buildVpnConfig } = await import('../.out/rt/vpn/VpnConfigBuilder.ts');
let bad = 0; const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const SELF = 'com.juwanh.zephyr';

ok(P.validBundle('com.tencent.wechat') && P.validBundle(' com.a_b.C1 ') && !P.validBundle('wechat') && !P.validBundle('1com.x') &&
  !P.validBundle('com..x') && !P.validBundle('com.x.') && !P.validBundle('com.x y') && !P.validBundle('a.' + 'b'.repeat(130)), 'bundle syntax');
let c = defaultPerApp();
ok(c.mode === M.OFF && c.apps.length === 0, 'default off');
ok(P.check(c, 'nope', SELF) === R.INVALID && P.check(c, SELF, SELF) === R.SELF && P.check(c, 'com.a.b', SELF) === R.OK, 'check');
c = P.add(c, ' com.a.b ', '', SELF);
ok(c.apps.length === 1 && c.apps[0].bundle === 'com.a.b', 'add trims');
ok(P.add(c, 'com.a.b', 'x', SELF) === undefined && P.check(c, 'com.a.b', SELF) === R.DUPLICATE, 'no dup');
c = P.merge(c, [{ bundle: 'com.a.b', label: 'App B' }, { bundle: 'com.c.d', label: 'D' }, { bundle: SELF, label: 'me' }, { bundle: 'bad', label: '' }], SELF);
ok(c.apps.length === 2 && c.apps[0].label === 'App B' && c.apps[1].bundle === 'com.c.d', 'merge updates label, skips self/invalid');
let full = defaultPerApp();
for (let i = 0; i < PER_APP_MAX; i++) full = P.add(full, 'com.x.a' + i, '', SELF);
ok(full.apps.length === PER_APP_MAX && P.check(full, 'com.y.z', SELF) === R.FULL, 'max ' + PER_APP_MAX);

// lists
ok(JSON.stringify(P.lists(c, SELF)) === '{"allowed":[],"excluded":[]}', 'off → no lists');
const allow = P.withMode(c, M.ALLOW);
ok(JSON.stringify(P.lists(allow, SELF).allowed) === '["com.a.b","com.c.d"]' && P.lists(allow, SELF).excluded.length === 0, 'allow');
ok(P.lists(P.withMode(defaultPerApp(), M.ALLOW), SELF).allowed.length === 0, 'allow + empty = off');
const deny = P.withMode(c, M.DENY);
ok(JSON.stringify(P.lists(deny, SELF).excluded) === '["com.a.b","com.c.d"]' && P.lists(deny, SELF).allowed.length === 0, 'deny');
ok(P.differs(c, allow, SELF) && !P.differs(c, P.withMode(defaultPerApp(), M.ALLOW), SELF) && P.differs(allow, deny, SELF), 'differs');
ok(JSON.stringify(P.remove(allow, 'com.a.b').apps.map((e) => e.bundle)) === '["com.c.d"]' && P.remove(allow, 'x.y').apps.length === 2, 'remove');

// codec (lenient, E42)
const rt = P.decode(P.encode(deny));
ok(rt.mode === M.DENY && rt.apps.length === 2 && rt.apps[0].label === 'App B', 'roundtrip');
ok(P.decode('garbage').mode === M.OFF && P.decode(undefined).apps.length === 0 && P.decode('null').mode === M.OFF, 'bad → default');
const lenient = P.decode(JSON.stringify({ mode: 'weird', apps: [{ bundle: 'com.ok.app' }, { bundle: 'bad' }, 5, null, { bundle: 'com.ok.app', label: 'dup' }, { bundle: 'com.x.y', label: 7 }] }));
ok(lenient.mode === M.OFF && lenient.apps.length === 2 && lenient.apps[0].label === '' && lenient.apps[1].label === '', 'lenient entries');

// intent + VpnConfig
const dir = fs.mkdtempSync(os.tmpdir() + '/pa-');
const st = new StartIntentStore(dir);
const base = { active: true, auto: false, mode: 'rule', mtu: 1500, ipv6: false, allowSimulated: false };
const iAllow = st.write({ ...base, excludedApps: ['com.e.x'], allowedApps: ['com.a.b', SELF, 'com.a.b', 'com.c.d'] });
ok(JSON.stringify(st.read().allowedApps) === JSON.stringify(['com.a.b', SELF, 'com.a.b', 'com.c.d']), 'intent stores allowedApps');
const cA = buildVpnConfig(iAllow, SELF);
ok(JSON.stringify(cA.trustedApplications) === '["com.a.b","com.c.d"]' && cA.blockedApplications === undefined, 'allow → trusted only (self, dups dropped)');
const iDeny = st.write({ ...base, excludedApps: ['com.a.b'], allowedApps: [] });
const cD = buildVpnConfig(iDeny, SELF);
ok(JSON.stringify(cD.blockedApplications) === JSON.stringify([SELF, 'com.a.b']) && cD.trustedApplications === undefined, 'deny → blocked self + list');
const old = StartIntentStore.decode(JSON.stringify({ v: 1, generation: 1, active: true, at: 1, auto: false, mode: 'rule', mtu: 1500, ipv6: false, excludedApps: [], allowSimulated: false }));
ok(Array.isArray(old.allowedApps) && old.allowedApps.length === 0 && buildVpnConfig(old, SELF).trustedApplications === undefined, 'old intent: no allow list');
ok(JSON.stringify(st.deactivate().allowedApps) === '[]' && st.amend === st.amend, 'deactivate keeps lists');
const kept = st.write({ ...base, excludedApps: [], allowedApps: ['com.a.b'] });
ok(JSON.stringify(st.amend({ mode: 'global' }).allowedApps) === '["com.a.b"]' && kept.generation === st.read().generation, 'amend keeps allowedApps');

console.log(bad ? `perapp FAILED ${bad}` : 'perapp OK');
if (bad) process.exit(1);
