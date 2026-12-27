// 契约 §22.a setActiveSubscription（MockEngine）× app/ActiveSubscription；§23.c runtimeConfigNotes 与日志行。
const { MockEngine } = await import('../.out/rt/engine/MockEngine.ts');
const { ZephyrError } = await import('../.out/rt/engine/ZephyrEngine.ts');
const { ActiveSubscription, ActivateKind } = await import('../.out/rt/app/ActiveSubscription.ts');
const { ConnectionCoordinator } = await import('../.out/rt/app/ConnectionCoordinator.ts');
let bad=0; const ok=(c,m)=>{ if(!c){bad++;console.log('FAIL',m);} };
const ids=(l)=>l.map(s=>s.id).join(',');
const e=new MockEngine({latencyScale:0});
await e.importSubscription('url','https://c.example/sub?token=1');
const start=e.subscriptions().value; ok(start.length>=3,'3 subs '+ids(start));
const [a,b,c]=start;
let emits=0; const sub=e.subscriptions().subscribe(()=>emits++); const e0=emits;
// 已是第一位：不改、不发
const same=await e.setActiveSubscription(a.id);
ok(ids(same)===ids(start)&&emits===e0,'first unchanged');
// 移到第一位，其余相对顺序不变
const moved=await e.setActiveSubscription(c.id);
ok(ids(moved)===[c.id,a.id,b.id].join(','),'moved '+ids(moved));
ok(ids(e.subscriptions().value)===ids(moved)&&emits===e0+1,'stream updated');
moved.pop(); ok(e.subscriptions().value.length===start.length,'returns a copy');
const back=await e.setActiveSubscription(b.id); ok(ids(back)===[b.id,c.id,a.id].join(','),'again '+ids(back));
// 不存在 → subscription_not_found
try{ await e.setActiveSubscription('nope'); ok(false,'should throw'); }catch(x){ ok(x instanceof ZephyrError&&x.code==='subscription_not_found','not found '+x.code); }
sub.cancel();
// app/ActiveSubscription
const e2=new MockEngine({latencyScale:0}); const l2=e2.subscriptions().value;
ok(ActiveSubscription.activeId(l2)===l2[0].id&&ActiveSubscription.activeId([])===undefined,'activeId');
let calls=0; const orig=e2.setActiveSubscription.bind(e2); e2.setActiveSubscription=(id)=>{calls++;return orig(id);};
let o=await ActiveSubscription.activate(e2,l2,l2[0]); ok(o.kind===ActivateKind.UNCHANGED&&calls===0,'unchanged no call');
o=await ActiveSubscription.activate(e2,l2,l2[1]); ok(o.kind===ActivateKind.SWITCHED&&o.subscriptions[0].id===l2[1].id&&calls===1,'switched');
o=await ActiveSubscription.activate(e2,e2.subscriptions().value,{...l2[0],id:'gone'}); ok(o.kind===ActivateKind.FAILED&&o.code==='subscription_not_found','failed code');
e2.setActiveSubscription=async()=>{throw new Error('boom')}; o=await ActiveSubscription.activate(e2,e2.subscriptions().value,l2[0]);
ok(o.kind===ActivateKind.FAILED&&o.code===undefined,'non-contract error');
// §23.c runtimeConfigNotes
const e3=new MockEngine({latencyScale:0});
const notes=await e3.runtimeConfigNotes('nebula'); ok(notes.length>0&&notes.every(n=>!n.includes(':')&&!n.includes(' ')),'nebula notes '+notes);
ok((await e3.runtimeConfigNotes('orbit')).length===0,'orbit none');
try{ await e3.runtimeConfigNotes('nope'); ok(false,'notes throw'); }catch(x){ ok(x.code==='subscription_not_found','notes not found'); }
// 日志：start 前一行；运行中切换 → 再一行 + 热加载
const logs=[]; const ls=e3.logs().subscribe(l=>logs.push(l));
const line=(l)=>l.message.startsWith('runtime config keeps subscription keys: ');
const cc=new ConnectionCoordinator(e3, undefined);
ok((await cc.logRuntimeNotes())==='runtime config keeps subscription keys: '+notes.join(', '),'coordinator line');
await cc.toggle(); ok(e3.connectionState().value.status==='connected','connected');
ok(logs.filter(line).length===1&&logs.find(line).level==='info','start logs notes once '+logs.map(l=>l.message));
const n0=logs.length; await e3.setActiveSubscription('orbit'); // orbit 无保留键：只记热加载
ok(logs.length===n0+1&&logs.at(-1).message.includes('reloaded')&&!line(logs.at(-1)),'reload no notes '+logs.slice(n0).map(l=>l.message));
await e3.setActiveSubscription('nebula');
ok(logs.slice(n0+1).some(line)&&logs.at(-1).message.includes('Nebula'),'reload with notes');
const n1=logs.length; await e3.setActiveSubscription('nebula'); ok(logs.length===n1,'no reload when unchanged');
await cc.toggle(); const n2=logs.length; await e3.setActiveSubscription('orbit'); ok(logs.length===n2,'no reload when disconnected');
ok((await cc.logRuntimeNotes())===undefined,'orbit active -> no line');
ls.cancel();
console.log(bad?'activesub FAIL '+bad:'activesub ok'); process.exit(bad?1:0);
