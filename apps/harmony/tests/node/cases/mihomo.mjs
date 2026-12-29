// 内核胶水（vpn/MihomoOhos、MihomoLoader、MihomoNative）+ 启动意图的可选设置（dns / tunStack / localProxy）。
// MIHOMO_OHOS_NODE（mihomo-ohos host-test.sh 编出的 .node）+ ZMIHOMO_FAKE（zm_* 替身）时走真实 napi 层；不设只测“未打包”。
import { copyFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
const { MihomoOhos } = await import('../.out/rt/vpn/MihomoOhos.ts');
const { MihomoLoader } = await import('../.out/rt/vpn/MihomoLoader.ts');
const { Mihomo } = await import('../.out/rt/vpn/MihomoNative.ts');
const { StartIntentStore } = await import('../.out/rt/vpn/StartIntent.ts');
const { CoreRuntimeConfig } = await import('../.out/rt/vpn/CoreRuntimeConfig.ts');
const { defaultSettings } = await import('../.out/rt/engine/Model.ts');
let bad = 0;
const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
const code = async (p) => { try { await p; return 'resolved'; } catch (e) { return e.code ?? String(e); } };
const dir = mkdtempSync(join(tmpdir(), 'zmh-'));
try {
  // ── 启动意图：可选设置 ──
  const st = new StartIntentStore(dir);
  const base = { active: true, auto: false, mode: 'global', mtu: 1400, ipv6: false, excludedApps: [], allowSimulated: false };
  const i0 = st.write(base);
  ok(i0.dns === undefined && i0.tunStack === undefined && i0.localProxy === undefined, 'v1 without optional fields');
  const s0 = CoreRuntimeConfig.settingsOf(st.read());
  const d = defaultSettings();
  ok(s0.tun.stack === d.tun.stack && JSON.stringify(s0.dns.nameservers) === JSON.stringify(d.dns.nameservers) && !s0.localProxyEnabled, 'defaults when absent');
  ok(s0.tun.mtu === 1400 && s0.tun.ipv6 === false && s0.dns.ipv6 === false, 'mtu / ipv6 from intent');
  const i1 = st.write({ ...base, dns: { fakeIp: false, nameservers: ['223.5.5.5'], fallback: ['tls://1.1.1.1'] }, tunStack: 'system', localProxy: { port: 7891, auth: false } });
  const r1 = st.read();
  ok(r1.generation === i1.generation && r1.tunStack === 'system' && r1.localProxy.port === 7891 && r1.dns.nameservers[0] === '223.5.5.5', 'round trip optional');
  const s1 = CoreRuntimeConfig.settingsOf(r1);
  const o1 = CoreRuntimeConfig.options(r1, s1, 42, '/x/ctl.sock');
  ok(o1.tun.stack === 'system' && o1.tun.fileDescriptor === 42 && o1.dns.fakeIp === false && o1.dns.fallback[0] === 'tls://1.1.1.1' && o1.mode === 'global', 'options from intent');
  // §25.f：kernelHome = 控制 socket 所在目录（zm_start 的 home_dir）
  ok(o1.kernelHome === '/x', '§25 kernelHome from controller socket');
  ok(CoreRuntimeConfig.kernelHomeOf('ctl.sock') === undefined && CoreRuntimeConfig.kernelHomeOf('/data/app/files/mihomo/ctl.sock') === '/data/app/files/mihomo', '§25 kernelHomeOf');
  ok(o1.localProxy && o1.localProxy.port === 7891 && o1.localProxy.auth === undefined, 'local proxy without auth');
  const r2 = StartIntentStore.decode(JSON.stringify({ ...r1, localProxy: { port: 7891, auth: true } }));
  ok(CoreRuntimeConfig.options(r2, CoreRuntimeConfig.settingsOf(r2), 1, 's').localProxy === undefined, 'auth without credential → off');
  ok(CoreRuntimeConfig.localProxy(CoreRuntimeConfig.settingsOf(r2), 'u:p').auth === 'u:p', 'auth with credential');
  const bogus = StartIntentStore.decode(JSON.stringify({ ...r1, tunStack: 'lwip', localProxy: { port: 70000, auth: false }, dns: { fakeIp: 1 } }));
  ok(bogus !== undefined && bogus.tunStack === undefined && bogus.localProxy === undefined && bogus.dns === undefined, 'bad optional fields dropped, intent kept');
  // §28：WebRTC 防泄漏随意图（启动 / amend / 断开）进 RuntimeOptions，缺省 = 关
  ok(o1.webrtcLeakProtection === false && s0.webrtcLeakProtection === false, '§28 default off');
  const iw = st.write({ ...base, webrtcLeakProtection: true });
  const rw = st.read();
  ok(rw.generation === iw.generation && rw.webrtcLeakProtection === true, '§28 round trip');
  ok(CoreRuntimeConfig.options(rw, CoreRuntimeConfig.settingsOf(rw), 1, 's').webrtcLeakProtection === true, '§28 → RuntimeOptions');
  const am = st.amend({ mode: 'rule', webrtcLeakProtection: false });
  ok(am.generation === iw.generation && am.webrtcLeakProtection === false && st.read().mode === 'rule', '§28 amend (hot)');
  st.amend({ mode: 'rule', webrtcLeakProtection: true });
  ok(StartIntentStore.decode(JSON.stringify({ ...rw, webrtcLeakProtection: 'yes' })).webrtcLeakProtection === false, '§28 non-bool → off');
  ok(st.deactivate().webrtcLeakProtection === true, '§28 deactivate keeps it');
  st.write({ ...base, dns: { fakeIp: false, nameservers: ['223.5.5.5'], fallback: ['tls://1.1.1.1'] }, tunStack: 'system', localProxy: { port: 7891, auth: false } });
  const off = st.deactivate();
  ok(!off.active && off.tunStack === 'system' && off.localProxy.port === 7891, 'deactivate keeps optional fields');

  // ── 内核胶水 ──
  ok(Mihomo.get().available === false, 'stub by default');
  Mihomo.get().setSocketHook(undefined);
  if (!process.env.MIHOMO_OHOS_NODE) {
    ok(!MihomoOhos.moduleAvailable(), 'no .so');
    ok(MihomoOhos.load([undefined]) === 'libmihomo_ohos.so not packaged', 'load → not packaged');
    ok(await MihomoLoader.install() === 'libmihomo_ohos.so not packaged', 'install → reason');
    ok(Mihomo.get().available === false, 'still stub');
    console.log('mihomo ok (no MIHOMO_OHOS_NODE: not-packaged path only)');
  } else {
    ok(MihomoOhos.moduleAvailable(), 'module');
    const e = MihomoOhos.load(['/nope/libzmihomo.so', undefined]);
    ok(typeof e === 'string' && /dlopen libzmihomo.so/.test(e), 'load fails with last error: ' + e);
    const lib = mkdtempSync(join(tmpdir(), 'zmh-lib-'));
    copyFileSync(process.env.ZMIHOMO_FAKE, join(lib, 'libzmihomo.so'));
    MihomoLoader.LIB_DIRS.push(lib);
    ok(await MihomoLoader.install() === undefined, 'install via lib dir fallback');
    const m = Mihomo.get();
    ok(m.available && m.version() === 'mihomo fake', 'installed');
    ok(await MihomoLoader.install() === undefined && Mihomo.get() === m, 'install idempotent');
    ok(await m.start('/h', 'bad', '/s') === 'parse config: bad', 'start error string');
    ok(await m.start('/h', 'ok', '/s') === undefined && m.running(), 'start ok → undefined');
    ok(await m.reload('ok') === undefined, 'reload ok');
    m.setMemoryLimit(5);
    ok(m.traffic().downTotal === 5 && m.traffic().upTotal === 3000000000, 'traffic');
    ok(await code(m.start('/h', 'a\0b', '/s')) === 'core_crashed', 'napi throw → core_crashed');
    const seen = [];
    m.setSocketHook(async (fd, net) => { seen.push(fd + net); return true; });
    ok(JSON.parse(await m.urlTest('[]', 'tcp6', 10, 1)).rc === 0 && seen[0] === '42tcp6', 'socket hook via wrapper');
    m.setSocketHook(() => Promise.reject(new Error('protect failed')));
    ok(JSON.parse(await m.urlTest('[]', 'tcp4', 10, 1)).rc === 4, 'protect rejection → refuse');
    m.setSocketHook(undefined);
    ok(JSON.parse(await m.urlTest('[]', 'tcp4', 10, 1)).rc === -1, 'uninstalled');
    m.stop();
    ok(!m.running(), 'stopped');
    rmSync(lib, { recursive: true, force: true });
    console.log('mihomo ok (napi + fake zm_*)');
  }
} finally {
  rmSync(dir, { recursive: true, force: true });
}
if (bad) { console.log(bad + ' failures'); process.exit(1); }
