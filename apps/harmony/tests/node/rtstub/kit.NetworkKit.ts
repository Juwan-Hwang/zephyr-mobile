export const vpnExtension = {};
export class VpnExtensionAbility { context: any; }
// NativeEngine / SubscriptionFetch：node 侧只测本地导入，不联网。
export const connection = {
  getDefaultNetSync: () => ({ netId: 100 }),
  getAddressesByName: async (h: string) => { throw new Error('dns disabled in tests: ' + h); },
};
export const http = {
  RequestMethod: { GET: 'GET' }, HttpDataType: { STRING: 0 },
  createHttp: () => ({ request: async (u: string) => { throw new Error('network disabled in tests: ' + u); }, destroy: () => {} }),
};
