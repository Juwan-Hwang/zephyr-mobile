#!/usr/bin/env node
// index.d.ts 是手写的唯一来源。本脚本：
//   1) 核对 index.d.ts 的 `export function` 名与 src/lib.rs 里 #[napi] 函数（snake_case → camelCase）一一对应；
//   2) 把 index.d.ts 写到 entry/src/main/cpp/types/libmihomo_ohos/index.d.ts（--check 只比对，不写）。
import { readFileSync, writeFileSync, mkdirSync } from 'node:fs';
import { dirname, join } from 'node:path';
import { fileURLToPath } from 'node:url';

const HERE = dirname(fileURLToPath(import.meta.url));
const check = process.argv.includes('--check');
const dts = readFileSync(join(HERE, 'index.d.ts'), 'utf8');
const rs = readFileSync(join(HERE, 'src/lib.rs'), 'utf8');
const camel = (s) => s.replace(/_([a-z])/g, (_, c) => c.toUpperCase());
const rsNames = [...rs.matchAll(/#\[napi(?:\([^\]]*\))?\]\s*(?:\/\/\/[^\n]*\n\s*)*pub fn (\w+)/g)].map((m) => camel(m[1]));
const dtsNames = [...dts.matchAll(/^export function (\w+)/gm)].map((m) => m[1]);
let fail = 0;
for (const n of rsNames) if (!dtsNames.includes(n)) { console.error(`index.d.ts 缺 ${n}（lib.rs 有 #[napi]）`); fail = 1; }
for (const n of dtsNames) if (!rsNames.includes(n)) { console.error(`index.d.ts 的 ${n} 在 lib.rs 里没有 #[napi] 函数`); fail = 1; }
const out = join(HERE, '../../entry/src/main/cpp/types/libmihomo_ohos/index.d.ts');
if (check) {
  let cur = '';
  try { cur = readFileSync(out, 'utf8'); } catch { /* 缺文件 */ }
  if (cur !== dts) { console.error(`${out} 与 index.d.ts 不一致：跑 node apps/harmony/native/mihomo-ohos/gen-dts.mjs`); fail = 1; }
} else if (!fail) {
  mkdirSync(dirname(out), { recursive: true });
  writeFileSync(out, dts);
}
if (fail) process.exit(1);
console.log(`mihomo-ohos: ${dtsNames.length} 个 napi 函数与 index.d.ts 一致${check ? '' : '，已同步到 entry'}`);
