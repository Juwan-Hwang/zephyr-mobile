import { Want, common } from './kit.AbilityKit';
export namespace connection {
  interface NetAddress { address: string; family?: number; port?: number }
  interface LinkAddress { address: NetAddress; prefixLength: number }
  interface RouteInfo { interface: string; destination: LinkAddress; gateway: NetAddress; hasGateway: boolean; isDefaultRoute: boolean; isExcludedRoute?: boolean }
  class NetHandle { netId: number }
  enum NetCap { NET_CAPABILITY_MMS = 0, NET_CAPABILITY_NOT_METERED = 11, NET_CAPABILITY_INTERNET = 12, NET_CAPABILITY_NOT_VPN = 15, NET_CAPABILITY_VALIDATED = 16 }
  enum NetBearType { BEARER_CELLULAR = 0, BEARER_WIFI = 1, BEARER_ETHERNET = 3, BEARER_VPN = 4 }
  interface NetCapabilities { linkUpBandwidthKbps?: number; linkDownBandwidthKbps?: number; networkCap?: Array<NetCap>; bearerTypes: Array<NetBearType> }
  interface HttpProxy { host: string; port: number; username?: string; password?: string; exclusionList: Array<string> }
  function getDefaultNetSync(): NetHandle;
  function getNetCapabilitiesSync(netHandle: NetHandle): NetCapabilities;
  function getAddressesByName(host: string): Promise<Array<NetAddress>>;
}
export namespace http {
  enum RequestMethod { GET = 'GET', POST = 'POST' }
  enum HttpDataType { STRING = 0, OBJECT = 1, ARRAY_BUFFER = 2 }
  enum ResponseCode { OK = 200 }
  interface HttpRequestOptions {
    method?: RequestMethod; expectDataType?: HttpDataType; usingCache?: boolean; header?: Object;
    readTimeout?: number; connectTimeout?: number; maxLimit?: number; maxRedirects?: number;
    usingProxy?: boolean | connection.HttpProxy;
  }
  interface HttpResponse { result: string | Object | ArrayBuffer; resultType: HttpDataType; responseCode: ResponseCode | number; header: Object }
  interface HttpRequest { request(url: string, options?: HttpRequestOptions): Promise<HttpResponse>; destroy(): void }
  function createHttp(): HttpRequest;
}
export class VpnExtensionContext { filesDir: string; applicationInfo: common.ApplicationInfo; resourceManager: import('./kit.LocalizationKit').resourceManager.ResourceManager }
export class VpnExtensionAbility {
  context: VpnExtensionContext;
  onCreate(want: Want): void;
  onDestroy(): void;
}
export namespace vpnExtension {
  type LinkAddress = connection.LinkAddress;
  type RouteInfo = connection.RouteInfo;
  function startVpnExtensionAbility(want: Want): Promise<void>;
  function stopVpnExtensionAbility(want: Want): Promise<void>;
  function createVpnConnection(context: VpnExtensionContext): VpnConnection;
  interface VpnConnection {
    create(config: VpnConfig): Promise<number>;
    protect(socketFd: number): Promise<void>;
    destroy(): Promise<void>;
    protectProcessNet(): Promise<void>;
  }
  interface VpnConfig {
    vpnId?: string; addresses: Array<LinkAddress>; routes?: Array<RouteInfo>; dnsAddresses?: Array<string>;
    searchDomains?: Array<string>; mtu?: number; isIPv4Accepted?: boolean; isIPv6Accepted?: boolean;
    isInternal?: boolean; isBlocking?: boolean; trustedApplications?: Array<string>; blockedApplications?: Array<string>;
  }
}
export namespace socket {
  interface NetAddress { address: string; port?: number; family?: number }
  interface TCPConnectOptions { address: NetAddress; timeout?: number }
  interface TCPSocket { connect(options: TCPConnectOptions): Promise<void>; close(): Promise<void> }
  function constructTCPSocketInstance(): TCPSocket;
}
