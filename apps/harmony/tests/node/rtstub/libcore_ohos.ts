// 'libcore_ohos.so' 的 node 替身：CORE_OHOS_NODE 指向 core-ohos host-test.sh 编出的主机 .node 时加载真实 napi 层，
// 否则默认导出 undefined（同 .so 未打包，NativeEngine.create 走“未打包”分支）。
import { createRequire } from 'node:module';
const p = process.env.CORE_OHOS_NODE;
const core = p ? createRequire(import.meta.url)(p) : undefined;
export default core;
