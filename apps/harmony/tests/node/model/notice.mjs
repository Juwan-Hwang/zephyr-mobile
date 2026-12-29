// M3 常驻通知纯逻辑：文案（同 Android）、进度循环、取消原因处理、重申请冷却。
const N = await import('../.out/rt/app/OngoingNotice.ts');
const { OngoingNotice: O, CancelHandling: C } = N;
let bad = 0; const ok = (c, m) => { if (!c) { bad++; console.log('FAIL', m); } };
ok(O.speed(2_800_000, 194_000) === '2.8 MB/s ↓ · 194 KB/s ↑', 'speed line: ' + O.speed(2_800_000, 194_000));
ok(O.speed(-5, 0).startsWith('0 B/s ↓'), 'negative clamps: ' + O.speed(-5, 0));
ok(O.route([{ name: 'AI', node: '东京 03' }, { name: '视频', node: '香港 HKT' }, { name: '其他', node: '' }]) === 'AI 东京 03 · 视频 香港 HKT · 其他', 'route');
ok(O.route([]) === '' && O.route([{ name: '', node: 'x' }]) === '', 'route empty');
ok(O.nextProgress(0) === 1 && O.nextProgress(1) === 2 && O.nextProgress(99) === 1 && O.nextProgress(-3) === 1, 'progress cycles 1..99');
ok(O.cancelHandling(N.CANCEL_USER_REMOVE_NOTIFICATION) === C.GIVE_UP, 'user removed notification → give up');
ok(O.cancelHandling(N.CANCEL_USER) === C.RETRY && O.cancelHandling(N.CANCEL_SYSTEM) === C.RETRY && O.cancelHandling(4) === C.RETRY, 'USER_CANCEL may be a system "not updated" cancel (F34-4) → retry');
ok(O.retryDelay(1) === 15000 && O.retryDelay(3) === 15000 && O.retryDelay(4) === -1 && O.retryDelay(0) === -1, 'retry ×3 at 15 s');
ok(N.REFRESH_MS <= 600000 && N.RENEW_MS <= 600000, 'refresh under the 10-min system limit');
console.log(bad ? `notice FAILED ${bad}` : 'notice OK');
if (bad) process.exit(1);
