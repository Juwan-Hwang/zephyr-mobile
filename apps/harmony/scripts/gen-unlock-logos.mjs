#!/usr/bin/env node
// 解锁检测服务 Logo（角色 D，copy-3.0 §24）：把 contract/unlock-logos 里的 SVG 原样拷到
// entry/src/main/resources/rawfile/unlock-logos/，并生成 ets/generated/UnlockLogos.ets（服务 id → 浅/深文件、fit、mark、hue）。
// PNG（二进制）不进鸿蒙提交：这些服务只出 mark 字母 + hue 回退图标。SVG 不在表里或加载失败同样回退字母。
// 用法：node apps/harmony/scripts/gen-unlock-logos.mjs [--check]
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const app = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const root = path.resolve(app, '../..');
const src = path.join(root, 'contract/unlock-logos');
const raw = path.join(app, 'entry/src/main/resources/rawfile/unlock-logos');
const svc = JSON.parse(fs.readFileSync(path.join(src, 'services.json'), 'utf8')).services;

const outs = {};
const used = new Set();
const lines = [];
for (const s of svc) {
  const l = s.logo;
  const svg = l && l.light.endsWith('.svg') && l.dark.endsWith('.svg');
  if (svg) { used.add(l.light); used.add(l.dark); }
  lines.push(`  ['${s.id}', { mark: '${s.mark}', hue: ${s.hue}, fit: '${svg ? l.fit : 'mark'}', light: '${svg ? l.light : ''}', dark: '${svg ? l.dark : ''}' }],`);
}
for (const f of used) outs[path.join(raw, f)] = fs.readFileSync(path.join(src, f), 'utf8');
outs[path.join(app, 'entry/src/main/ets/generated/UnlockLogos.ets')] = `// 由 scripts/gen-unlock-logos.mjs 生成，勿手改。来源 contract/unlock-logos/services.json。
// fit：glyph / padded / wide / tile / bare 按 SVG 绘制（bare 不加底板）；mark = 无 SVG（PNG 不进鸿蒙提交），只出字母图标。

export interface UnlockLogo {
  mark: string;
  hue: number;
  fit: string;
  light: string;
  dark: string;
}

export const UNLOCK_LOGOS: Map<string, UnlockLogo> = new Map<string, UnlockLogo>([
${lines.join('\n')}
]);
`;

const check = process.argv.includes('--check');
let dirty = false;
if (check && fs.existsSync(raw)) {
  for (const f of fs.readdirSync(raw)) {
    if (!outs[path.join(raw, f)]) { console.error(`多余：${path.relative(root, path.join(raw, f))}`); dirty = true; }
  }
}
for (const [f, s] of Object.entries(outs)) {
  if (check) {
    if (!fs.existsSync(f) || fs.readFileSync(f, 'utf8') !== s) { console.error(`过期：${path.relative(root, f)}`); dirty = true; }
  } else {
    fs.mkdirSync(path.dirname(f), { recursive: true });
    fs.writeFileSync(f, s);
  }
}
if (!check) console.log(`写出 ${Object.keys(outs).length} 个文件`);
process.exit(dirty ? 1 : 0);
