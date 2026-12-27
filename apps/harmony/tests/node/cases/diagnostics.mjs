// 契约 §22.b redactDiagnostic（Mock / Native 共用的 ArkTS 版，形状同核心与 Android Diagnostics.fallbackRedact）、
// §20.d③ geodata missing 判定、§23.c 日志行。
const { Diagnostics, MAX_DIAGNOSTIC_CHARS } = await import('../.out/rt/engine/Diagnostics.ts');
const { MockEngine } = await import('../.out/rt/engine/MockEngine.ts');
let bad=0; const ok=(c,m)=>{ if(!c){bad++;console.log('FAIL',m);} };
const R=(t)=>Diagnostics.fallbackRedact(t);
// 与核心 diagnostic.rs 测试同一输入
const r=R('fetch  failed:\n https://user:pw@sub.example.com/api/subscribe?token=SECRET （超时）');
ok(!r.includes('SECRET')&&!r.includes('pw')&&!r.includes('subscribe')&&!r.includes('user'),'no secrets '+r);
ok(r==='fetch failed: https://sub.example.com/••• （超时）','shape '+r);
ok(!r.includes('\n')&&!r.includes('  '),'folded');
ok(R('geodata missing: GeoSite.dat')==='geodata missing: GeoSite.dat','plain kept');
ok(R('  a \t b\n\nc ')==='a b c','collapse');
ok(R('http://h.example:8080')==='http://h.example:8080','bare host kept');
ok(R('x https://a.b:8443/p?t=1, y')==='x https://a.b:8443/••• y','comma ends? '+R('x https://a.b:8443/p?t=1, y'));
ok(R('see "https://a.b/x"!')==='see "https://a.b/•••"!','quote ends');
ok(R('链接https://a.b/c?token=z。完')==='链接https://a.b/•••。完','cjk end '+R('链接https://a.b/c?token=z。完'));
ok(R('HTTPS://U:P@A.B/x').indexOf('U:P')<0,'case-insensitive scheme '+R('HTTPS://U:P@A.B/x'));
ok(R('https://a.b?token=1')==='https://a.b/•••','query only');
ok(R('https://u@a.b')==='https://a.b/•••','userinfo only');
const long=R('错'.repeat(300)); ok(MAX_DIAGNOSTIC_CHARS===240&&long.length===241&&long.endsWith('…'),'cut '+long.length);
ok(R('错'.repeat(240))==='错'.repeat(240),'exactly 240 kept');
const emoji=R('😀'.repeat(250)); ok([...emoji].length===241&&emoji.endsWith('…')&&!/[\ud800-\udbff]…$/.test(emoji),'code points');
ok(R('')==='','empty');
// geodata missing（同 Android isGeodataMissing：只认 core_crashed）
ok(Diagnostics.isGeodataMissing({code:'core_crashed',message:'  geodata missing: GeoIP.dat'}),'geo');
ok(Diagnostics.isGeodataMissing({code:'core_crashed',message:'Geodata Missing: x'}),'geo case');
ok(!Diagnostics.isGeodataMissing({code:'internal',message:'geodata missing: x'}),'geo only core_crashed');
ok(!Diagnostics.isGeodataMissing(undefined),'geo undefined');
// 错误详情 = redact(message)，空 → undefined
ok(Diagnostics.failureDetail({code:'core_crashed',message:' geodata missing:\n  GeoIP.dat '},R)==='geodata missing: GeoIP.dat','detail');
ok(Diagnostics.failureDetail({code:'internal',message:'  \n '},R)===undefined,'blank detail');
// §23.c
ok(Diagnostics.runtimeNotesLine([])===undefined,'no line for empty');
ok(Diagnostics.runtimeNotesLine(['hosts','dns.use-hosts'])==='runtime config keeps subscription keys: hosts, dns.use-hosts','line');
// MockEngine 委托同一实现
const e=new MockEngine({latencyScale:0});
ok(e.redactDiagnostic('a  https://x:y@h.example/p?token=t')==='a https://h.example/•••','mock redact');
console.log(bad?'diagnostics FAIL '+bad:'diagnostics ok'); process.exit(bad?1:0);
