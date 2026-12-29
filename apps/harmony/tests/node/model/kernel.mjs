// 契约 §27.a / §27.b：内核选择（鸿蒙只有 mihomo）、设置宽松解码、存的值保留。
const { Kernels, KernelKind, defaultSettings, copySettings } = await import('../.out/rt/engine/Model.ts');
const { SettingsCodec } = await import('../.out/rt/engine/SettingsCodec.ts');
let bad = 0; const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
ok(JSON.stringify(Kernels.available()) === '["mihomo"]', 'harmony: mihomo only');
ok(defaultSettings().kernel === 'mihomo', 'default mihomo');
ok(Kernels.parse('sing-box') === 'singbox' && Kernels.parse(' SingBox ') === 'singbox' && Kernels.parse('mihomo') === 'mihomo', 'parse');
ok(Kernels.parse('xray') === undefined && Kernels.parse(undefined) === undefined, 'parse unknown');
const av = Kernels.available();
ok(Kernels.effective(KernelKind.SINGBOX, av) === 'mihomo' && Kernels.fellBack(KernelKind.SINGBOX, av), 'singbox falls back');
ok(Kernels.effective(KernelKind.MIHOMO, av) === 'mihomo' && !Kernels.fellBack(KernelKind.MIHOMO, av), 'mihomo');
ok(Kernels.effective(KernelKind.SINGBOX, ['mihomo', 'singbox']) === 'singbox', 'available singbox');
ok(Kernels.displayName(KernelKind.SINGBOX) === 'sing-box' && Kernels.displayName(KernelKind.MIHOMO) === 'mihomo', 'names');
// 解码：缺字段 = mihomo；桌面写法 sing-box 读成 singbox 并原样保存；未知值只回落该字段
ok(SettingsCodec.decode('{}').kernel === 'mihomo', 'missing → mihomo');
const sb = SettingsCodec.decode('{"kernel":"sing-box","onDemand":false}');
ok(sb.kernel === 'singbox' && sb.onDemand === false, 'sing-box kept');
ok(SettingsCodec.decode(SettingsCodec.encode(sb)).kernel === 'singbox', 'round trip');
const x = SettingsCodec.decode('{"kernel":"xray","onDemand":false}');
ok(x.kernel === 'mihomo' && x.onDemand === false, 'unknown → mihomo, rest kept');
ok(SettingsCodec.decode('{"kernel":3}').kernel === 'mihomo', 'non-string');
ok(copySettings(sb).kernel === 'singbox', 'copy keeps kernel');
console.log(bad ? 'FAILED ' + bad : 'kernel OK'); process.exit(bad ? 1 : 0);
