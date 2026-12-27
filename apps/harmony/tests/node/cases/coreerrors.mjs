// 契约 §16.b① MobileError → ErrorCode 表逐行比对（engine/CoreErrors.ets；core-ohos message = '<变体名>: <详情>'）。
const { CoreErrors, CoreErrorKind: K, CoreCall: C } = await import('../.out/rt/engine/CoreErrors.ts');
const { ZephyrError } = await import('../.out/rt/engine/ZephyrEngine.ts');
let bad = 0;
const eq = (a, b, m) => { if (a !== b) { bad++; console.log('FAIL', m, a, '!=', b); } };
const code = (msg, call = C.OTHER) => CoreErrors.from(new Error(msg), call).code;

// 前缀解析
eq(CoreErrors.kindOf('SceneNotFound: ai2'), K.SCENE_NOT_FOUND, 'kind prefix');
eq(CoreErrors.kindOf('Cancelled'), K.CANCELLED, 'kind bare Cancelled');
eq(CoreErrors.kindOf('join: task panicked'), undefined, 'kind non-core');
eq(CoreErrors.kindOf('Invalid: a: b: c'), K.INVALID, 'kind first colon');

// Io：ENOSPC → storage_full，其余 internal
eq(code('Io: No space left on device (os error 28)'), 'storage_full', 'io enospc');
eq(code('Io: permission denied'), 'internal', 'io other');
// Invalid：订阅类调用 → subscription_invalid；规则输入类 → rule_input_invalid；其余 internal
for (const c of [C.PARSE_IMPORT_PAYLOAD, C.IMPORT_SUBSCRIPTION, C.PREVIEW_SUBSCRIPTION_UPDATE, C.UPDATE_SUBSCRIPTION]) eq(code('Invalid: x', c), 'subscription_invalid', 'invalid ' + c);
for (const c of [C.TEST_RULE, C.OVERRIDE_HOST, C.CONNECTION_TRACE, C.SET_SCENE_NODE_FILTER]) eq(code('Invalid: x', c), 'rule_input_invalid', 'invalid ' + c);
eq(code('Invalid: x'), 'internal', 'invalid other');
// Corrupt → internal
eq(code('Corrupt: bad header', C.NODE_INDEX), 'internal', 'corrupt');
// NotFound
for (const c of [C.NODE, C.NODE_DETAIL, C.SCENE_CANDIDATES, C.HOST_TRACE, C.CONNECTION_TRACE]) eq(code('NotFound: 1', c), 'node_not_found', 'notfound ' + c);
for (const c of [C.GROUP_MEMBERS, C.SELECT_IN_GROUP, C.TEST_GROUP]) eq(code('NotFound: g', c), 'group_not_found', 'notfound ' + c);
eq(code('NotFound: 节点库未建立', C.NODE), 'subscription_not_found', 'notfound no store');
eq(code('NotFound: x'), 'internal', 'notfound other');
// 一对一
eq(code('RuleInputInvalid: x'), 'rule_input_invalid', 'rii');
eq(code('SubscriptionInvalid: x'), 'subscription_invalid', 'si');
eq(code('StaleToken: 3'), 'stale_token', 'stale');
eq(code('SubscriptionNotFound: s'), 'subscription_not_found', 'snf');
eq(code('SceneNotFound: s', C.SET_SCENE_NODE_FILTER), 'scene_not_found', 'scene nf');
eq(code('NotRunning: no socket'), 'not_running', 'not running');
eq(code('Cancelled'), 'cancelled', 'cancelled');
// 非核心错误 / 非 Error / 已是 ZephyrError
eq(code('napi: something'), 'internal', 'non-core');
eq(CoreErrors.from('weird', C.OTHER).code, 'internal', 'string thrown');
const z = new ZephyrError('core_crashed', 'x');
eq(CoreErrors.from(z, C.OTHER), z, 'zephyr passthrough');
eq(CoreErrors.from(new Error('SceneNotFound: ai'), C.OTHER).message, 'SceneNotFound: ai', 'message kept for logs');

if (bad) { console.log('coreerrors FAILED', bad); process.exit(1); } else console.log('coreerrors ok');
