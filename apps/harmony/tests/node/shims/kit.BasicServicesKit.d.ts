export interface BusinessError extends Error { code: number; data?: Object }
export namespace deviceInfo {
  const distributionOSVersion: string;
  const osFullName: string;
}
