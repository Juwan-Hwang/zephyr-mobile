import fs from 'node:fs';
export const fileIo = {
  OpenMode: { READ_ONLY: 0, WRITE_ONLY: 1, READ_WRITE: 2, CREATE: 0o100, TRUNC: 0o1000, APPEND: 0o2000 },
  accessSync: (p: string) => fs.existsSync(p),
  mkdirSync: (p: string, r?: boolean) => fs.mkdirSync(p, { recursive: !!r }),
  openSync: (p: string, m: number = 0) => ({
    fd: fs.openSync(p, (m & 0o2000) ? 'a' : (m & 3) === 0 ? 'r' : (m & 0o1000) || (m & 0o100) ? 'w' : 'r+'), path: p, name: p }),
  writeSync: (fd: number, s: string | ArrayBuffer) => typeof s === 'string' ? fs.writeSync(fd, s) : fs.writeSync(fd, new Uint8Array(s)),
  readSync: (fd: number, b: ArrayBuffer, o?: { offset?: number; length?: number }) =>
    fs.readSync(fd, new Uint8Array(b), 0, o?.length ?? b.byteLength, o?.offset ?? null),
  statSync: (p: string) => { const st = fs.statSync(p, { bigint: true }); return { size: Number(st.size), ino: st.ino }; },
  listFileSync: (p: string) => fs.readdirSync(p),
  fsyncSync: (fd: number) => fs.fsyncSync(fd),
  closeSync: (f: any) => fs.closeSync(typeof f === 'number' ? f : f.fd),
  renameSync: (a: string, b: string) => fs.renameSync(a, b),
  readTextSync: (p: string, o?: { offset?: number; length?: number }) => {
    if (o === undefined || (o.offset === undefined && o.length === undefined)) return fs.readFileSync(p, 'utf8');
    const fd = fs.openSync(p, 'r');
    try {
      const len = o.length ?? Math.max(0, fs.fstatSync(fd).size - (o.offset ?? 0));
      const b = Buffer.alloc(len); const n = fs.readSync(fd, b, 0, len, o.offset ?? 0); return b.subarray(0, n).toString('utf8');
    } finally { fs.closeSync(fd); }
  },
  unlinkSync: (p: string) => fs.unlinkSync(p),
};
export const statfs = { getFreeSize: async (p: string) => fs.statfsSync(p).bavail * fs.statfsSync(p).bsize };
