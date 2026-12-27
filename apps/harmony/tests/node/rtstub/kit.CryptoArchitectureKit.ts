import { randomBytes } from 'node:crypto';
export const cryptoFramework = { createRandom: () => ({ generateRandomSync: (n: number) => ({ data: new Uint8Array(randomBytes(n)) }) }) };
