#!/usr/bin/env node
// 由 core-mobile 的 UniFFI 导出生成 core-ohos 的 napi 转发（src/generated.rs）与类型声明（index.d.ts）。
// 规则与 tools/check-contract-exports.mjs 相同：`#[…uniffi::export…] impl X { pub fn … }` 的方法与顶层 `pub fn`，
// 以及 uniffi Record / Enum 类型。一对一转发，只做类型转换，不加业务逻辑。
//
// 用法：node apps/harmony/native/core-ohos/gen-bindings.mjs          重新生成（同时写 entry/src/main/cpp/types/libcore_ohos/index.d.ts）
//       node apps/harmony/native/core-ohos/gen-bindings.mjs --check  只比对，生成结果与仓库不一致则退出 1
//
// 类型映射（JS 侧）：
//   String→string，bool→boolean，i32/u32/u16/f32/f64/i64→number；Vec<u8>（资源正文，§27.j）→ napi Uint8Array（TypedArray，不是 Node Buffer）；
//   u64：标识（字段 / 参数名 id、ids、node_id、previous，及 scanTargets / globalNode / clearGlobalNode / clearSceneSelection 的返回）→ bigint，
//        其余（计数、字节、耗时、token、offset）→ number；
//   Option<T> 与带 `uniffi(default = 字面量)` 的标量字段：对象字段可缺省（undefined；后者缺省取该默认值），返回值与数组元素为 null，入参 undefined / null 都收；Vec<T>→T[]，HashMap<String,String>→Record<string,string>；
//   枚举→字符串，取契约 contract/zephyr-engine.md 的序列化名（snake_case；ImportPayloadKind.clashInstall 照契约）；
//   BuildProgress 回调→(phase, done, total) => boolean | void；返回 false 取消；
//   MobileError→Error，message = `<变体名>: <详情>`（见 src/support.rs to_napi）。
//   耗时的方法（建库、编译规则、订阅导入/更新、MihomoClient 走控制 socket 的全部方法…，见 ASYNC）返回 Promise。
import { readFileSync, readdirSync, writeFileSync } from 'node:fs';
import { join, dirname } from 'node:path';
import { fileURLToPath } from 'node:url';

const here = dirname(fileURLToPath(import.meta.url));
const root = join(here, '../../../..');
const srcDir = join(root, 'core-mobile/src');
const check = process.argv.includes('--check');

// ── 配置 ────────────────────────────────────────────────────────────────
const ASYNC = new Set([
  'MobileCore.rebuild_nodes', 'MobileCore.rebuild_mock_nodes', 'MobileCore.rebuild_nodes_with_progress',
  'MobileCore.rebuild_mock_nodes_with_progress', 'MobileCore.import_subscription',
  'MobileCore.preview_subscription_update', 'MobileCore.update_subscription', 'MobileCore.runtime_config', 'MobileCore.runtime_config_for',
  'MobileCore.runtime_config_for_with', 'MobileCore.singbox_resources',
  'MobileCore.delete_subscription', 'MobileCore.set_active_subscription', 'MobileCore.sync_subscription_rules',
  'MobileCore.rebuild_from_subscriptions', 'MobileCore.compile_rule_layer', 'MobileCore.load_rules',
  'MobileCore.seed_kernel_geodata', 'MobileCore.compile_geo', 'MobileCore.compile_rule_provider',
  'MobileCore.set_override_script', 'MobileCore.undo_override_script', 'MobileCore.test_override_script',
  'MihomoClient.*', 'UnlockRunner.run',
]);
const ID_NAMES = new Set(['id', 'ids', 'node_id', 'previous']);
const ID_RETURNS = new Set(['MobileCore.scan_targets', 'MobileCore.global_node', 'MobileCore.clear_global_node', 'MobileCore.clear_scene_selection']);
// 契约里不是 snake_case 的枚举序列化名
const ENUM_NAME_OVERRIDE = { 'ImportPayloadKind.ClashInstall': 'clashInstall' };
// 手写在 src/lib.rs 的 napi 类（UniFFI Object）
const CLASSES = { MobileCore: 'JsMobileCore', MihomoClient: 'JsMihomoClient', UnlockRunner: 'JsUnlockRunner' };
// 只在 core-ohos 的 cargo feature 下编译的源文件（契约 §24.e：unlock 默认不编进 libcore_ohos，build.sh 打开）：
// 生成的 Rust 条目加 #[cfg(feature = …)]；index.d.ts 照常声明（ArkTS 侧按 typeof 判断 .so 是否带这些导出）。
const FEATURE_FILES = { 'unlock.rs': 'unlock' };
const cfgOf = (file) => (FEATURE_FILES[file] ? `#[cfg(feature = "${FEATURE_FILES[file]}")]\n` : '');

// ── 解析 core-mobile ────────────────────────────────────────────────────
const snake = (s) => s.replace(/([a-z0-9])([A-Z])/g, '$1_$2').toLowerCase();
const camel = (s) => s.replace(/_([a-z0-9])/g, (_, c) => c.toUpperCase());
const EXP = String.raw`#\[(?:cfg_attr\(\s*feature\s*=\s*"uniffi"\s*,\s*)?uniffi::export`;

function block(src, open) {
  let i = open + 1, d = 1;
  while (d && i < src.length) { if (src[i] === '{') d++; else if (src[i] === '}') d--; i++; }
  return src.slice(open + 1, i - 1);
}
function docBefore(src, idx) {
  const lines = src.slice(0, idx).split('\n');
  lines.pop();
  const out = [];
  while (lines.length) {
    const l = lines.pop().trim();
    if (l.startsWith('///')) out.unshift(l.replace(/^\/\/\/\s?/, ''));
    else if (l.startsWith('#[')) continue;
    else break;
  }
  return out;
}

const records = new Map(); // name -> {mod, fields:[{name,type,doc}], doc}
const enums = new Map(); // name -> {mod, variants:[name], doc}
const fns = []; // {owner|null, name, params:[{name,type}], ret, doc, file}
const files = readdirSync(srcDir).filter((f) => f.endsWith('.rs')).sort();
for (const f of files) {
  const src = readFileSync(join(srcDir, f), 'utf8');
  const mod = f.replace(/\.rs$/, '');
  for (const m of src.matchAll(/uniffi::(Record|Enum)\b[^\n]*\n(?:\s*(?:#\[[^\n]*|\/\/\/[^\n]*)\n)*\s*pub (struct|enum) (\w+)/g)) {
    const name = m[3];
    const open = src.indexOf('{', m.index + m[0].length);
    const body = block(src, open);
    const doc = docBefore(src, m.index + m[0].indexOf('pub '));
    if (m[1] === 'Record') {
      const fields = [];
      for (const fm of body.matchAll(/((?:[ \t]*\/\/\/[^\n]*\n)*)((?:[ \t]*#\[[^\n]*\n)*)[ \t]*pub (\w+):\s*([^\n]+?),[ \t]*(?:\/\/[^\n]*)?(?=\n|$)/g)) {
        // 非 Option 标量字段带 `uniffi(default = <字面量>)`：JS 侧可缺省，缺省取该默认值（与 Swift / Kotlin 的默认参数一致，旧调用照常编译）
        const dm = fm[2].match(/uniffi\(default\s*=\s*(true|false|-?\d+(?:\.\d+)?)\s*\)/);
        fields.push({ name: fm[3], type: fm[4].trim(), doc: fm[1].split('\n').map((l) => l.trim().replace(/^\/\/\/\s?/, '')).filter(Boolean), dflt: dm ? dm[1] : undefined });
      }
      records.set(name, { mod, fields, doc, file: f });
    } else {
      const variants = [...body.replace(/\/\/[^\n]*/g, '').matchAll(/^\s*(\w+)\s*,?\s*$/gm)].map((v) => v[1]);
      enums.set(name, { mod, variants, doc, file: f });
    }
  }
  const implRe = new RegExp(`${EXP}\\)?\\]\\s*impl\\s+(\\w+)\\s*\\{`, 'g');
  let m;
  while ((m = implRe.exec(src))) {
    const open = m.index + m[0].length - 1;
    const body = block(src, open);
    for (const fm of body.matchAll(/\n {4}pub fn (\w+)\s*\(([^{]*?)\)\s*(?:->\s*([^{]*?))?\s*\{/g)) {
      fns.push({ owner: m[1], name: fm[1], ...sig(fm[2], fm[3]), doc: docBefore(body, fm.index + 1), file: f });
    }
  }
  for (const fm of src.matchAll(new RegExp(`${EXP}\\)?\\]\\s*pub fn (\\w+)\\s*\\(([^{]*?)\\)\\s*(?:->\\s*([^{]*?))?\\s*\\{`, 'g'))) {
    fns.push({ owner: null, name: fm[1], ...sig(fm[2], fm[3]), doc: docBefore(src, fm.index), file: f });
  }
}

function splitTop(s) {
  const out = []; let d = 0, cur = '';
  for (const c of s) {
    if (c === '<' || c === '(') d++;
    if (c === '>' || c === ')') d--;
    if (c === ',' && d === 0) { out.push(cur); cur = ''; } else cur += c;
  }
  if (cur.trim()) out.push(cur);
  return out.map((x) => x.trim()).filter(Boolean);
}
function parseType(s) {
  s = s.trim().replace(/\b(?:crate|std|super)::(?:\w+::)*/g, '');
  const lt = s.indexOf('<');
  if (lt < 0) return { n: s.replace(/^dyn\s+/, '') };
  return { n: s.slice(0, lt).trim(), a: splitTop(s.slice(lt + 1, s.lastIndexOf('>'))).map(parseType) };
}
function sig(params, ret) {
  const ps = splitTop(params).filter((p) => !/^&\s*self$/.test(p)).map((p) => {
    const i = p.indexOf(':');
    return { name: p.slice(0, i).trim(), type: parseType(p.slice(i + 1)) };
  });
  let r = ret ? parseType(ret) : { n: '()' };
  let fallible = false;
  if (r.n === 'Result') { fallible = true; r = r.a[0]; }
  return { params: ps, ret: r, fallible };
}

// ── 类型映射 ────────────────────────────────────────────────────────────
const NUM = { i32: 'i32', u32: 'u32', i64: 'i64', f64: 'f64' };
const core = (n) => {
  if (records.has(n)) return `zc::${records.get(n).mod}::${n}`;
  if (enums.has(n)) return `zc::${enums.get(n).mod}::${n}`;
  throw new Error(`unknown type ${n}`);
};
const fnSuffix = (n) => snake(n);
// Vec<u8>：二进制正文（§27.j KernelResourceBody / KernelFile），JS 侧 Uint8Array（napi TypedArray；声明与实现同一类型），不逐字节转数组
const isBytes = (t) => t.n === 'Vec' && t.a?.[0]?.n === 'u8';
function jsRust(t, id) {
  switch (t.n) {
    case 'String': case 'bool': return t.n;
    case 'i32': case 'u32': case 'i64': case 'f64': return t.n;
    case 'u16': return 'u32';
    case 'f32': return 'f64';
    case 'u64': return id ? 'BigInt' : 'i64';
    case '()': return '()';
    case 'Option': return `Option<${jsRust(t.a[0], id)}>`;
    case 'Vec': return isBytes(t) ? 'Uint8Array' : `Vec<${jsRust(t.a[0], id)}>`;
    case 'HashMap': return 'HashMap<String, String>';
    case 'Box': return 'ProgressFn';
  }
  if (records.has(t.n)) return t.n;
  if (enums.has(t.n)) return 'String';
  throw new Error(`jsRust ${JSON.stringify(t)}`);
}
function toJs(e, t, id) {
  switch (t.n) {
    case 'String': case 'bool': case 'i32': case 'u32': case 'i64': case 'f64': case '()': case 'HashMap': return e;
    case 'u16': case 'f32': return `${e} as ${jsRust(t, id)}`;
    case 'u64': return id ? `BigInt::from(${e})` : `${e} as i64`;
    case 'Option': { const inner = toJs('v', t.a[0], id); return inner === 'v' ? e : `${e}.map(|v| ${inner})`; }
    case 'Vec': { if (isBytes(t)) return `Uint8Array::new(${e})`; const inner = toJs('v', t.a[0], id); return inner === 'v' ? e : `${e}.into_iter().map(|v| ${inner}).collect()`; }
  }
  if (records.has(t.n)) return `${fnSuffix(t.n)}_to_js(${e})`;
  if (enums.has(t.n)) return `${fnSuffix(t.n)}_to_js(${e})`;
  throw new Error(`toJs ${JSON.stringify(t)}`);
}
// 返回表达式，可含 `?`；所在上下文返回 napi Result
function fromJs(e, t, id, what) {
  switch (t.n) {
    case 'String': case 'bool': case 'i32': case 'u32': case 'i64': case 'f64': case 'HashMap': return e;
    case 'u16': return `u16_from(${e}, "${what}")?`;
    case 'f32': return `${e} as f32`;
    case 'u64': return id ? `big_u64(${e}, "${what}")?` : `u64_from(${e}, "${what}")?`;
    case 'Option': { const inner = fromJs('v', t.a[0], id, what); return inner === 'v' ? e : `${e}.map(|v| -> Result<_> { Ok(${inner}) }).transpose()?`; }
    case 'Vec': { if (isBytes(t)) return `${e}.to_vec()`; const inner = fromJs('v', t.a[0], id, what); return inner === 'v' ? e : `${e}.into_iter().map(|v| -> Result<_> { Ok(${inner}) }).collect::<Result<Vec<_>>>()?`; }
    case 'Box': return `JsProgress::boxed(${e})`;
  }
  if (records.has(t.n)) return `${fnSuffix(t.n)}_from_js(${e})?`;
  if (enums.has(t.n)) return `${fnSuffix(t.n)}_from_js(&${e})?`;
  throw new Error(`fromJs ${JSON.stringify(t)}`);
}
// Option 的 JS 形态：对象字段缺省（undefined），返回值与数组元素是 null（napi 把 None 转成 null），入参两者都收。
function dts(t, id, ret = false) {
  switch (t.n) {
    case 'String': return 'string';
    case 'bool': return 'boolean';
    case 'i32': case 'u32': case 'i64': case 'f64': case 'u16': case 'f32': return 'number';
    case 'u64': return id ? 'bigint' : 'number';
    case '()': return 'void';
    case 'Option': return `${dts(t.a[0], id, ret)} | ${ret ? 'null' : 'undefined'}`;
    case 'Vec': { if (isBytes(t)) return 'Uint8Array'; const i = dts(t.a[0], id, true); return i.includes('|') ? `Array<${i}>` : `${i}[]`; }
    case 'HashMap': return 'Record<string, string>';
    case 'Box': return 'BuildProgressFn';
  }
  if (records.has(t.n) || enums.has(t.n)) return t.n;
  throw new Error(`dts ${JSON.stringify(t)}`);
}
const enumJs = (en, v) => ENUM_NAME_OVERRIDE[`${en}.${v}`] || snake(v);

// 只生成签名可达的类型
const used = new Set();
function visit(t) {
  if (t.a) t.a.forEach(visit);
  if (used.has(t.n)) return;
  if (records.has(t.n)) { used.add(t.n); records.get(t.n).fields.forEach((f) => visit(parseType(f.type))); }
  else if (enums.has(t.n)) used.add(t.n);
}
const forwarded = fns.filter((f) => !(f.owner && f.name === 'new'));
fns.forEach((f) => { f.params.forEach((p) => visit(p.type)); visit(f.ret); });
used.add('BuildPhase');

// ── 生成 Rust ───────────────────────────────────────────────────────────
const rs = [];
rs.push(`// @generated by apps/harmony/native/core-ohos/gen-bindings.mjs — 不要手改，改生成器后重新生成。
// core-mobile 的 UniFFI 导出一对一转发给 ArkTS（类型映射见生成器头注释）。
#![allow(clippy::all, dead_code, unused_imports)]

use std::collections::HashMap;

use napi_derive_ohos::napi;
use napi_ohos::bindgen_prelude::{BigInt, Uint8Array};
use napi_ohos::Result;
use zephyr_mobile_core as zc;

use crate::support::*;
use crate::{JsMihomoClient, JsMobileCore};
#[cfg(feature = "unlock")]
use crate::JsUnlockRunner;
`);
const docLines = (doc, ind = '') => doc.map((l) => `${ind}/// ${l}`.trimEnd()).join('\n') + (doc.length ? '\n' : '');
const sorted = (m) => [...m.keys()].filter((k) => used.has(k)).sort();
for (const name of sorted(enums)) {
  const { variants, doc, file } = enums.get(name);
  const c = core(name), s = fnSuffix(name), cfg = cfgOf(file);
  rs.push(`${docLines(doc)}${cfg}pub fn ${s}_to_js(v: ${c}) -> String {
    match v {
${variants.map((v) => `        ${c}::${v} => "${enumJs(name, v)}",`).join('\n')}
    }
    .to_string()
}

${cfg}pub fn ${s}_from_js(v: &str) -> Result<${c}> {
    Ok(match v {
${variants.map((v) => `        "${enumJs(name, v)}" => ${c}::${v},`).join('\n')}
        _ => return Err(invalid(format!("${name}: unknown value {v:?}"))),
    })
}
`);
}
for (const name of sorted(records)) {
  const { fields, doc, file } = records.get(name);
  const c = core(name), s = fnSuffix(name), cfg = cfgOf(file);
  const ft = fields.map((f) => ({ ...f, t: parseType(f.type), id: ID_NAMES.has(f.name) }));
  rs.push(`${docLines(doc)}${cfg}#[napi(object)]
pub struct ${name} {
${ft.map((f) => `${docLines(f.doc, '    ')}    pub ${f.name}: ${f.dflt !== undefined ? `Option<${jsRust(f.t, f.id)}>` : jsRust(f.t, f.id)},`).join('\n')}
}

${cfg}pub fn ${s}_to_js(v: ${c}) -> ${name} {
    ${name} {
${ft.map((f) => `        ${f.name}: ${f.dflt !== undefined ? `Some(${toJs(`v.${f.name}`, f.t, f.id)})` : toJs(`v.${f.name}`, f.t, f.id)},`).join('\n')}
    }
}

${cfg}pub fn ${s}_from_js(v: ${name}) -> Result<${c}> {
    Ok(${c} {
${ft.map((f) => `        ${f.name}: ${f.dflt !== undefined ? `v.${f.name}.unwrap_or(${f.dflt})` : fromJs(`v.${f.name}`, f.t, f.id, `${name}.${camel(f.name)}`)},`).join('\n')}
    })
}
`);
}

const isAsync = (f) => f.owner && (ASYNC.has(`${f.owner}.${f.name}`) || ASYNC.has(`${f.owner}.*`));
function emitFn(f, ind) {
  const key = `${f.owner}.${f.name}`;
  const retId = ID_RETURNS.has(key);
  const args = f.params.map((p) => `${p.name}: ${jsRust(p.type, ID_NAMES.has(p.name))}`);
  const conv = f.params.map((p) => {
    const ex = fromJs(p.name, p.type, ID_NAMES.has(p.name), camel(p.name));
    return ex === p.name ? null : `${ind}    let ${p.name} = ${ex};`;
  }).filter(Boolean);
  const call = (recv) => `${recv}${f.name}(${f.params.map((p) => p.name).join(', ')})`;
  const rt = jsRust(f.ret, retId);
  const out = toJs('r', f.ret, retId);
  const lines = [docLines(f.doc, ind).trimEnd()].filter(Boolean);
  if (!f.owner && FEATURE_FILES[f.file]) lines.push(`${ind}#[cfg(feature = "${FEATURE_FILES[f.file]}")]`);
  lines.push(`${ind}#[napi]`);
  if (!f.owner) {
    lines.push(`${ind}pub fn ${f.name}(${args.join(', ')}) -> Result<${rt}> {`);
    lines.push(...conv);
    lines.push(`${ind}    let r = ${call('zc::' + f.file.replace(/\.rs$/, '') + '::')}${f.fallible ? '.map_err(to_napi)?' : ''};`);
  } else if (isAsync(f)) {
    lines.push(`${ind}pub async fn ${f.name}(&self${args.map((a) => ', ' + a).join('')}) -> Result<${rt}> {`);
    lines.push(...conv);
    lines.push(`${ind}    let inner = self.inner.clone();`);
    lines.push(`${ind}    let r = blocking(move || ${f.fallible ? call('inner.') : `Ok(${call('inner.')})`}).await?;`);
  } else {
    lines.push(`${ind}pub fn ${f.name}(&self${args.map((a) => ', ' + a).join('')}) -> Result<${rt}> {`);
    lines.push(...conv);
    lines.push(`${ind}    let r = ${call('self.inner.')}${f.fallible ? '.map_err(to_napi)?' : ''};`);
  }
  lines.push(`${ind}    Ok(${out})`, `${ind}}`);
  return lines.join('\n');
}

rs.push('// ── 顶层函数 ──\n');
for (const f of forwarded.filter((f) => !f.owner)) rs.push(emitFn(f, '') + '\n');
for (const [owner, cls] of Object.entries(CLASSES)) {
  // 同一个类按源文件分块：feature 源文件里的方法单独一个 #[cfg] #[napi] impl 块
  const ms = forwarded.filter((f) => f.owner === owner);
  const groups = new Map();
  for (const f of ms) { const k = FEATURE_FILES[f.file] ?? ''; if (!groups.has(k)) groups.set(k, []); groups.get(k).push(f); }
  for (const [feat, g] of [...groups.entries()].sort((a, b) => a[0].localeCompare(b[0]))) {
    const cfg = feat ? `#[cfg(feature = "${feat}")]\n` : '';
    rs.push(`// ── ${owner}（${g.length} 个方法${feat ? `，feature ${feat}` : ''}）──\n${cfg}#[napi]\nimpl ${cls} {\n${g.map((f) => emitFn(f, '    ')).join('\n\n')}\n}\n`);
  }
}
const unknownOwners = [...new Set(forwarded.filter((f) => f.owner && !CLASSES[f.owner]).map((f) => f.owner))];
if (unknownOwners.length) throw new Error(`新的 UniFFI Object 需要在 lib.rs 手写 napi 类并加进 CLASSES：${unknownOwners}`);

// ── 生成 index.d.ts ────────────────────────────────────────────────────
const jsDoc = (doc, ind = '') => (doc.length ? `${ind}/** ${doc.join(' ')} */\n` : '');
const d = [];
d.push(`// @generated by apps/harmony/native/core-ohos/gen-bindings.mjs — 不要手改。
// libcore_ohos.so 的 ArkTS/TS 类型声明。用法：import core from 'libcore_ohos.so';
// 约定：节点 id 是 bigint（64 位指纹）；其余数字是 number；枚举是契约序列化名字符串；
// 失败抛 Error，message = '<MobileError 变体名>: <详情>'（Cancelled 只有变体名），平台按契约 §16.b① 映射 ErrorCode。

/** 建库进度回调；返回 false 取消（核心随后以 Cancelled 失败），其它返回值继续。 */
export type BuildProgressFn = (phase: BuildPhase, done: number, total: number) => boolean | void;
`);
for (const name of sorted(enums)) {
  const { variants, doc } = enums.get(name);
  d.push(`${jsDoc(doc)}export type ${name} = ${variants.map((v) => `'${enumJs(name, v)}'`).join(' | ')};\n`);
}
for (const name of sorted(records)) {
  const { fields, doc } = records.get(name);
  d.push(`${jsDoc(doc)}export interface ${name} {\n${fields.map((f) => {
    const t = parseType(f.type), id = ID_NAMES.has(f.name);
    const opt = t.n === 'Option';
    return `${jsDoc(f.doc, '  ')}  ${camel(f.name)}${opt || f.dflt !== undefined ? '?' : ''}: ${dts(opt ? t.a[0] : t, id)};`;
  }).join('\n')}\n}\n`);
}
function dtsFn(f, ind) {
  const key = `${f.owner}.${f.name}`;
  const ps = f.params.map((p) => {
    const opt = p.type.n === 'Option';
    return `${camel(p.name)}: ${dts(p.type, ID_NAMES.has(p.name))}`;
  });
  let r = dts(f.ret, ID_RETURNS.has(key), true);
  if (isAsync(f)) r = `Promise<${r}>`;
  return `${jsDoc(f.doc, ind)}${ind}${f.owner ? '' : 'export function '}${camel(f.name)}(${ps.join(', ')}): ${r};`;
}
d.push(`/** core-ohos 自身版本（Cargo 包版本）。 */
export function version(): string;
/** zephyr-core 链接探针（同 coreGreeting）。 */
export function greeting(): string;
`);
for (const f of forwarded.filter((f) => !f.owner)) d.push(dtsFn(f, '') + '\n');
const ctorDoc = {
  MobileCore: ['dataDir：应用沙箱 filesDir 下的目录；失败抛 Error。'],
  MihomoClient: ['socketPath：mihomo external-controller 的 unix socket 路径（只连本机控制口）。'],
  UnlockRunner: ['一次解锁检测（契约 §24.b）；取消是粘性的，下次检测新建。只在 .so 带 unlock feature 时存在。'],
};
for (const [owner] of Object.entries(CLASSES)) {
  const ctor = fns.find((f) => f.owner === owner && f.name === 'new');
  const ms = forwarded.filter((f) => f.owner === owner);
  d.push(`export class ${owner} {\n${jsDoc(ctorDoc[owner], '  ')}  constructor(${ctor.params.map((p) => `${camel(p.name)}: ${dts(p.type, false)}`).join(', ')});\n${ms.map((f) => dtsFn(f, '  ')).join('\n')}\n}\n`);
}

// ── 写出 / 比对 ─────────────────────────────────────────────────────────
// entry 模块经 oh-package 的 file: 依赖（entry/src/main/cpp/types/libcore_ohos）引用同一份声明：两处内容完全相同。
const outputs = {
  [join(here, 'src/generated.rs')]: rs.join('\n'),
  [join(here, 'index.d.ts')]: d.join('\n'),
  [join(here, '../../entry/src/main/cpp/types/libcore_ohos/index.d.ts')]: d.join('\n'),
};
let drift = 0;
for (const [p, text] of Object.entries(outputs)) {
  let old = '';
  try { old = readFileSync(p, 'utf8'); } catch {}
  if (old === text) continue;
  if (check) { console.error(`过期：${p}（运行 node apps/harmony/native/core-ohos/gen-bindings.mjs）`); drift++; }
  else writeFileSync(p, text);
}
const nTop = forwarded.filter((f) => !f.owner).length;
console.log(`core-ohos：转发 ${forwarded.length} 个导出（顶层 ${nTop}，${Object.keys(CLASSES).map((o) => `${o} ${forwarded.filter((f) => f.owner === o).length}`).join('，')}），类型 ${[...used].length} 个` + (check ? (drift ? '；生成结果过期' : '；生成结果是最新的') : ''));
if (drift) process.exit(1);
