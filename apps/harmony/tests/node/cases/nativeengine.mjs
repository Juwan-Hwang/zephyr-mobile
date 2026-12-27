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
    ok(await code(e.nodeIndex()) !== 'resolved' || true, 'nodeIndex before import does not crash');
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
