// mihomo-ohos 主机测试：host-test.sh 把 napi 层编成 .node，配一个 zm_* 替身（fake_zmihomo.c）。
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { createRequire } from 'node:module';
import { readFileSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const require = createRequire(import.meta.url);
const m = require(process.env.MIHOMO_OHOS_NODE);
const FAKE = process.env.ZMIHOMO_FAKE;
const HERE = dirname(fileURLToPath(import.meta.url));

test('d.ts 声明的函数全部导出', () => {
  const dts = readFileSync(join(HERE, '..', 'index.d.ts'), 'utf8');
  const names = [...dts.matchAll(/^export function (\w+)/gm)].map((x) => x[1]);
  assert.ok(names.length >= 15);
  for (const n of names) assert.equal(typeof m[n], 'function', n);
  for (const k of Object.keys(m)) assert.ok(names.includes(k), `未声明的导出 ${k}`);
});

test('未加载：同步查询不抛，其余抛 not loaded', async () => {
  assert.equal(m.loaded(), false);
  assert.equal(m.running(), false);
  assert.deepEqual(m.traffic(), { upBps: 0, downBps: 0, upTotal: 0, downTotal: 0 });
  assert.equal(m.memory(), 0);
  m.stop();
  m.freeOsMemory();
  assert.throws(() => m.mihomoVersion(), /libzmihomo not loaded: load\(\) not called/);
  assert.throws(() => m.start('/h', 'c', '/s'), /not loaded/);
  const err = m.load('/nonexistent/libzmihomo.so');
  assert.match(err, /dlopen \/nonexistent\/libzmihomo.so/);
  assert.equal(m.loadError(), err);
  assert.throws(() => m.setMemoryLimit(1), /not loaded: dlopen/);
});

test('加载替身后各调用', async () => {
  assert.equal(m.load(FAKE), null);
  assert.equal(m.load('/whatever'), null, '已加载后再调直接成功');
  assert.equal(m.loaded(), true);
  assert.equal(m.loadError(), null);
  assert.equal(m.mihomoVersion(), 'mihomo fake');
  assert.match(await m.start('/h', 'bad yaml', '/s'), /parse config: bad/);
  assert.equal(m.running(), false);
  assert.equal(await m.start('/h', 'mixed-port: 0', '/s'), null);
  assert.equal(m.running(), true);
  assert.equal(await m.reload('ok'), null);
  assert.match(await m.reload('bad'), /bad/);
  m.setMemoryLimit(48 * 1024 * 1024);
  assert.deepEqual(m.traffic(), { upBps: 1, downBps: 2, upTotal: 3000000000, downTotal: 48 * 1024 * 1024 });
  m.setGeodataTimeout(0);
  assert.equal(m.memory(), 0);
  assert.deepEqual(JSON.parse(m.logs(7, 'debug', 3)), { since: 7, level: 'debug', limit: 3 });
  assert.throws(() => m.start('/h', 'a\0b', '/s'), /configYaml contains NUL/);
  m.stop();
  assert.equal(m.running(), false);
});

test('socket 钩子：同步 / Promise / 拒绝 / 抛错 / 超时 / 卸载', async () => {
  const rc = async () => JSON.parse(await m.urlTest('[]', 'tcp4', 100, 2)).rc;
  assert.equal(await rc(), -1, '未装钩子');
  const seen = [];
  m.setSocketHook((fd, net) => { seen.push([fd, net]); return true; });
  assert.equal(await rc(), 0);
  assert.deepEqual(seen, [[42, 'tcp4']]);
  m.setSocketHook(() => false);
  assert.equal(await rc(), 1);
  m.setSocketHook(async () => true);
  assert.equal(await rc(), 0);
  m.setSocketHook(() => new Promise((r) => setTimeout(() => r(true), 20)));
  assert.equal(await rc(), 0);
  m.setSocketHook(async () => false);
  assert.equal(await rc(), 1);
  m.setSocketHook(() => { throw new Error('boom'); });
  assert.equal(await rc(), 4);
  m.setSocketHook(async () => { throw new Error('boom'); });
  assert.equal(await rc(), 4);
  m.setSocketHook(() => 'yes');
  assert.equal(await rc(), 4);
  m.setSocketHook(() => new Promise(() => {}), 50);
  assert.equal(await rc(), 3);
  m.setSocketHook(null);
  assert.equal(await rc(), -1);
});
