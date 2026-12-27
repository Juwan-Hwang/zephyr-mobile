/*
 * 契约 §20.d / docs/geodata.md（对照 Android BundledGeodata）：HAP 的 rawfile/geodata/ 里带固定快照（geoip.metadb +
 * GeoSite.dat，构建时 tools/fetch-geodata.sh 按 tools/geodata.lock 拉取并校验，不入库）。每次 zm_start 前，内核目录
 * （filesDir/mihomo）里还没有的文件从 rawfile 拷进去——首次启动、清数据后、升级新增了文件时。已有的从不覆盖（mihomo 的
 * geo 自动更新可能刷新过）。先写临时名再 rename，拷到一半崩溃也不会留下截断的正式文件。
 * 快照齐全时 zm_set_geodata_timeout(0)（只用本地文件，不联网），否则保留默认 15 s 下载上限。
 */
import { fileIo } from '@kit.CoreFileKit';
import { resourceManager } from '@kit.LocalizationKit';

export class BundledGeodata {
  static readonly RAW_DIR: string = 'geodata';
  static readonly TMP_SUFFIX: string = '.zgtmp';
  static readonly CHUNK: number = 64 * 1024;

  /** rawfile/geodata/ 下的文件名（构建没带快照时为空）。 */
  static bundled(rm: resourceManager.ResourceManager): string[] {
    try {
      return rm.getRawFileListSync(BundledGeodata.RAW_DIR)
        .filter((n: string) => n.length > 0 && !n.startsWith('.') && n.indexOf('/') < 0)
        .sort();
    } catch (e) {
      return [];
    }
  }

  /** 纯函数：names 里 dir 中还不存在的（名字带 / 或以 . 开头的跳过）。 */
  static missing(names: string[], exists: (name: string) => boolean): string[] {
    return names.filter((n: string) => n.length > 0 && n.indexOf('/') < 0 && !n.startsWith('.') && !exists(n));
  }

  /** names 全在 dir 里（此时内核不必下载）。 */
  static allPresent(names: string[], dir: string): boolean {
    if (names.length === 0) {
      return false;
    }
    for (const n of names) {
      if (!fileIo.accessSync(dir + '/' + n)) {
        return false;
      }
    }
    return true;
  }

  /** 把缺的拷进 dir，返回拷入的文件名；单个失败跳过（onError），mihomo 随后报 `geodata missing:`。 */
  static install(rm: resourceManager.ResourceManager, dir: string, onError?: (name: string, e: Object) => void): string[] {
    if (!fileIo.accessSync(dir)) {
      fileIo.mkdirSync(dir, true);
    }
    BundledGeodata.cleanTemps(dir);
    const copied: string[] = [];
    const todo = BundledGeodata.missing(BundledGeodata.bundled(rm), (n: string) => fileIo.accessSync(dir + '/' + n));
    for (const name of todo) {
      const raw = BundledGeodata.RAW_DIR + '/' + name;
      const tmp = dir + '/' + name + '.' + Date.now().toString(36) + BundledGeodata.TMP_SUFFIX;
      try {
        const rfd = rm.getRawFdSync(raw);
        try {
          BundledGeodata.copyRange(rfd.fd, rfd.offset, rfd.length, tmp);
        } finally {
          rm.closeRawFdSync(raw);
        }
        // rename 前再查一次：期间出现的文件不替换。
        if (!fileIo.accessSync(dir + '/' + name)) {
          fileIo.renameSync(tmp, dir + '/' + name);
          copied.push(name);
        }
      } catch (e) {
        if (onError !== undefined) {
          onError(name, e as Object);
        }
      } finally {
        try {
          if (fileIo.accessSync(tmp)) {
            fileIo.unlinkSync(tmp);
          }
        } catch (ignored) {
          // 下次 cleanTemps 再删。
        }
      }
    }
    return copied;
  }

  /** rawfile 的 fd 是整个 HAP：只读 [offset, offset + length)。 */
  private static copyRange(srcFd: number, offset: number, length: number, dst: string): void {
    const out = fileIo.openSync(dst, fileIo.OpenMode.CREATE | fileIo.OpenMode.WRITE_ONLY | fileIo.OpenMode.TRUNC);
    try {
      const buf = new ArrayBuffer(BundledGeodata.CHUNK);
      let pos = 0;
      while (pos < length) {
        const want = Math.min(BundledGeodata.CHUNK, length - pos);
        const n = fileIo.readSync(srcFd, buf, { offset: offset + pos, length: want });
        if (n <= 0) {
          throw new Error('short read at ' + pos + '/' + length);
        }
        fileIo.writeSync(out.fd, n === BundledGeodata.CHUNK ? buf : buf.slice(0, n));
        pos += n;
      }
      fileIo.fsyncSync(out.fd);
    } finally {
      fileIo.closeSync(out);
    }
  }

  private static cleanTemps(dir: string): void {
    try {
      for (const n of fileIo.listFileSync(dir)) {
        if (n.endsWith(BundledGeodata.TMP_SUFFIX)) {
          fileIo.unlinkSync(dir + '/' + n);
        }
      }
    } catch (e) {
      // 列不出就算了。
    }
  }
}
