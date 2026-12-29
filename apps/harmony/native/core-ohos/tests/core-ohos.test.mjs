// core-ohos 主机测试：同一份 napi 代码编成主机 .node（host-test.sh），在 Node.js 里加载，
// 核对 index.d.ts 声明的每个名字都真的导出了，并跑一遍转换路径（bigint id、枚举字符串、可选字段、错误前缀、进度回调与取消）。
// 用法：apps/harmony/native/core-ohos/host-test.sh
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync, mkdtempSync, rmSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const core = createRequire(import.meta.url)(process.env.CORE_OHOS_NODE);
const dts = readFileSync(join(here, '../index.d.ts'), 'utf8');
const now = Date.now();
const YAML = 'proxies:\n'
  + '  - {name: a, server: a.example, port: 443, type: trojan, password: p}\n'
  + '  - {name: b, server: b.example, port: 8443, type: vmess, uuid: 00000000-0000-0000-0000-000000000000, alterId: 0, cipher: auto}\n'
  + 'sniffer:\n  enable: true\n'
  + 'rules:\n  - DOMAIN-SUFFIX,claude.ai,a\n  - MATCH,a\n';

// 只在 cargo feature 下编译的导出（generated.rs / lib.rs 里 #[cfg(feature = "…")] 的 napi 条目），index.d.ts 照常声明。
// host-test.sh 用 ZEPHYR_OHOS_FEATURES 编、经 CORE_OHOS_FEATURES 传进来：开着的 feature 要求导出，关着的要求不导出。
const camel = (s) => s.replace(/_([a-z0-9])/g, (_, c) => c.toUpperCase());
function featureGated(generatedRs, libRs) {
  const gated = new Map(); // 'fn' | 'Class' | 'Class.method' → feature
  const jsName = new Map([...libRs.matchAll(/#\[napi\(js_name = "(\w+)"\)\]\npub struct (\w+)/g)].map(([, js, rs]) => [rs, js]));
  for (const [, f, js] of libRs.matchAll(/#\[cfg\(feature = "(\w+)"\)\]\n#\[napi\(js_name = "(\w+)"\)\]\npub struct/g)) gated.set(js, f);
  for (const [, f, fn] of generatedRs.matchAll(/#\[cfg\(feature = "(\w+)"\)\]\n#\[napi\]\npub (?:async )?fn (\w+)\(/g)) gated.set(camel(fn), f);
  for (const src of [generatedRs, libRs]) {
    for (const [, f, rs, body] of src.matchAll(/#\[cfg\(feature = "(\w+)"\)\]\n#\[napi\]\nimpl (\w+) \{\n([\s\S]*?)\n\}\n/g)) {
      const cls = jsName.get(rs) ?? rs;
      for (const [, m] of body.matchAll(/#\[napi[^\]]*\]\n\s*pub (?:async )?fn (\w+)\(/g)) gated.set(`${cls}.${camel(m)}`, f);
    }
  }
  return gated;
}
const features = new Set((process.env.CORE_OHOS_FEATURES ?? '').split(',').map((x) => x.trim()).filter(Boolean));
const gated = featureGated(readFileSync(join(here, '../src/generated.rs'), 'utf8'), readFileSync(join(here, '../src/lib.rs'), 'utf8'));
const expectExport = (name, ...owners) => {
  for (const k of [name, ...owners]) {
    const f = gated.get(k);
    if (f !== undefined && !features.has(f)) return false;
  }
  return true;
};

test('feature 门控的声明能从 Rust 源里认出来', () => {
  assert.equal(gated.get('unlockCatalog'), 'unlock');
  assert.equal(gated.get('UnlockRunner'), 'unlock');
  assert.equal(gated.get('MobileCore.unlockResults'), 'unlock');
  assert.equal(gated.get('MobileCore.recordUnlock'), 'unlock');
  assert.equal(gated.get('version'), undefined);
  assert.equal(gated.get('MobileCore.subscriptions'), undefined);
});

test('index.d.ts 声明的函数、类与方法：必备的都已导出，feature 关着的都不导出', () => {
  const check = (present, has, name) => assert.equal(present, has, `${name}${has ? '' : '（feature 关着）'}`);
  for (const [, fn] of dts.matchAll(/^export function (\w+)\(/gm)) check(typeof core[fn] === 'function', expectExport(fn), fn);
  for (const [, cls, body] of dts.matchAll(/^export class (\w+) \{\n([\s\S]*?)\n\}/gm)) {
    const hasCls = expectExport(cls);
    check(typeof core[cls] === 'function', hasCls, cls);
    if (!hasCls) continue;
    for (const [, m] of body.matchAll(/^  (\w+)\(/gm)) {
      if (m !== 'constructor') check(typeof core[cls].prototype[m] === 'function', expectExport(`${cls}.${m}`, cls), `${cls}.${m}`);
    }
  }
});

test('顶层函数', () => {
  assert.match(core.version(), /^\d+\.\d+\.\d+/);
  assert.equal(core.greeting(), core.coreGreeting());
  const red = core.redactDiagnostic('fetch   failed: https://u:p@sub.example.com/api/v1/client?token=SECRET  end');
  assert.ok(!red.includes('SECRET') && !red.includes('u:p'), red);
  assert.ok(!/\s{2}/.test(red));
  assert.equal(core.isPublicFetchAddress('10.0.0.1'), false);
  assert.equal(core.isPublicFetchAddress('1.1.1.1'), true);
  const t = core.fetchTarget('https://example.com/sub');
  assert.equal(t.host, 'example.com');
  assert.equal(t.port, 443);
  assert.equal(t.https, true);
  const p = core.parseImportPayload('https://example.com/sub?token=1');
  assert.equal(p.kind, 'url');
  assert.equal(p.items.length, 1);
  assert.throws(() => core.parseImportPayload('not a payload'), /^Error: (Invalid|SubscriptionInvalid): /);
});

test('MobileCore：mock 建库、查询、bigint id、延迟、场景', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'core-ohos-'));
  try {
    const c = new core.MobileCore(dir);
    assert.deepEqual(c.subscriptionsSummary(), { count: 0, totalNodes: 0 });
    const r = await c.rebuildMockNodes(0.001);
    assert.ok(r.total > 0 && typeof r.diff.added === 'number' && typeof r.tookMillis === 'number', JSON.stringify(r));
    const idx = c.nodeIndex();
    assert.equal(idx.total, r.total);
    const q = c.queryNodes('');
    const page = c.nodeRows(q.token, 0, 5);
    assert.equal(page.rows.length, 5);
    const row = page.rows[0];
    assert.equal(typeof row.id, 'bigint');
    assert.equal(typeof row.subscription, 'number');
    assert.equal(c.nodeDetail(row.id).row.id, row.id);
    c.recordLatencies([{ id: row.id, ms: 42, at: now }]);
    assert.deepEqual(c.cachedLatencies([row.id, page.rows[1].id], now, 0), [42, null]);
    assert.ok(c.testedCount(now, 0) >= 1);
    const scenes = c.scenes(now);
    assert.ok(Array.isArray(scenes) && scenes.length > 0);
    assert.ok(['ai', 'video', 'other', 'custom'].includes(scenes[0].kind), scenes[0].kind);
    assert.ok(['auto', 'manual', 'subscription_group'].includes(scenes[0].source));
    assert.throws(() => c.sceneFunnel('no-such-scene', now, 0, 300), /^Error: SceneNotFound: /);
    assert.throws(() => c.nodeRows(q.token, -1, 5), /^Error: Invalid: /);
    assert.throws(() => c.nodeDetail(5)); // id 必须是 bigint
    for (const id of c.scanTargets('', 3, now, 0)) assert.equal(typeof id, 'bigint');
    const policy = c.failoverPolicy();
    c.setFailoverPolicy({ ...policy, threshold: policy.threshold + 1 });
    assert.equal(c.failoverPolicy().threshold, policy.threshold + 1);
    assert.equal(typeof c.storageInfo().nodesBytes, 'number');
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('进度回调：阶段是字符串，返回 false 取消', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'core-ohos-'));
  try {
    const c = new core.MobileCore(dir);
    const phases = new Set();
    await c.rebuildMockNodesWithProgress(0.001, (phase, done, total) => {
      phases.add(phase);
      assert.equal(typeof done, 'number');
      assert.equal(typeof total, 'number');
    });
    assert.ok(phases.size > 0 && [...phases].every((p) => ['parse', 'index', 'write'].includes(p)), [...phases].join());
    // 取消在下一次回调生效；mock 建库够大时阶段内会多次回调
    let calls = 0;
    await assert.rejects(c.rebuildMockNodesWithProgress(0.05, () => { calls++; return false; }), /^Error: Cancelled$/);
    assert.ok(calls >= 1);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('订阅：导入、设为生效、runtimeConfigNotes、runtimeConfig', async () => {
  const dir = mkdtempSync(join(tmpdir(), 'core-ohos-'));
  try {
    const c = new core.MobileCore(dir);
    const sub = await c.importSubscription('t', undefined, { body: YAML, nowMillis: now }, 0, undefined);
    assert.equal(sub.nodeCount, 2);
    assert.equal(sub.url, undefined);
    const sub2 = await c.importSubscription('u', 'https://example.com/s', { body: YAML, nowMillis: now }, 24, undefined);
    const list = await c.setActiveSubscription(sub2.id);
    assert.equal(list[0].id, sub2.id);
    assert.deepEqual(c.subscriptions().map((s) => s.id), list.map((s) => s.id));
    assert.ok(c.runtimeConfigNotes(sub.id).some((k) => k.startsWith('sniffer')), JSON.stringify(c.runtimeConfigNotes(sub.id)));
    const yaml = await c.runtimeConfig(sub.id, {
      dns: { fakeIp: true, nameservers: ['223.5.5.5'], fallback: [], ipv6: false },
      tun: { stack: 'gvisor', mtu: 9000, ipv6: false, strictRoute: true, fileDescriptor: 7 },
      mode: 'rule', controllerSocket: join(dir, 'ctl.sock'), findProcess: false, logLevel: 'info',
    });
    assert.match(yaml, /proxies/);
    await assert.rejects(c.runtimeConfig(sub.id, {
      dns: { fakeIp: true, nameservers: [], fallback: [], ipv6: false },
      tun: { stack: 'nope', mtu: 9000, ipv6: false, strictRoute: true },
      mode: 'rule', controllerSocket: '', findProcess: false, logLevel: 'info',
    }), /^Error: Invalid: TunStackKind/);
    await assert.rejects(c.setActiveSubscription('missing'), /^Error: SubscriptionNotFound: /);
    await c.deleteSubscription(sub.id);
    assert.equal(c.subscriptionsSummary().count, 1);
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
});

test('MihomoClient：控制 socket 不存在时 Promise 拒绝', async () => {
  const m = new core.MihomoClient(join(tmpdir(), 'no-such-mihomo.sock'));
  await assert.rejects(m.version(), /^Error: (NotRunning|Io): /);
});
