// 'libmihomo_ohos.so' 的 node 替身：MIHOMO_OHOS_NODE 指向 mihomo-ohos host-test.sh 编出的主机 .node 时加载真实 napi 层
// （配 ZMIHOMO_FAKE 的 zm_* 替身），否则默认导出 undefined（同 .so 未打包）。
import { createRequire } from 'node:module';
const p = process.env.MIHOMO_OHOS_NODE;
const m = p ? createRequire(import.meta.url)(p) : undefined;
export default m;
