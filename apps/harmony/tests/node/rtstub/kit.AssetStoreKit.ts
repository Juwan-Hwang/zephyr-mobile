// @kit.AssetStoreKit 的内存替身（同一 node 进程内共享，用例可经 globalThis.__assetStore 清空 / 注入失败）。
const store: Map<string, Uint8Array> = (globalThis as any).__assetStore ?? ((globalThis as any).__assetStore = new Map());
const key = (m: Map<number, any>) => Buffer.from(m.get(0x50000002) as Uint8Array).toString('latin1');
const err = (code: number) => Object.assign(new Error('asset ' + code), { code });
export const asset = {
  Tag: { SECRET: 0x50000001, ALIAS: 0x50000002, ACCESSIBILITY: 0x20000003, RETURN_TYPE: 0x20000010 },
  Accessibility: { DEVICE_POWERED_ON: 0, DEVICE_FIRST_UNLOCKED: 1, DEVICE_UNLOCKED: 2 },
  ReturnType: { ALL: 0, ATTRIBUTES: 1 },
  add: async (m: Map<number, any>) => { if ((globalThis as any).__assetFail) throw err(24000001); if (store.has(key(m))) throw err(24000003); store.set(key(m), m.get(0x50000001)); },
  query: async (m: Map<number, any>) => { if ((globalThis as any).__assetFail) throw err(24000001); const v = store.get(key(m)); if (!v) throw err(24000002); return [new Map([[0x50000001, v]])]; },
  update: async (q: Map<number, any>, u: Map<number, any>) => { if ((globalThis as any).__assetFail) throw err(24000001); if (!store.has(key(q))) throw err(24000002); store.set(key(q), u.get(0x50000001)); },
  remove: async (q: Map<number, any>) => { store.delete(key(q)); },
};
