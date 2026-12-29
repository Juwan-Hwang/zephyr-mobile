/*
 * 契约 §26.b `testOverrideScript(source, sampleYaml)` 的样本 = 订阅自己的原始正文。核心保存但不导出它，平台按订阅记下最近一次
 * 拉取 / 导入的正文（同 Android ScriptSamples、iOS），放在 <filesDir>/script-samples/<id>.yaml。导入与更新时写，删除订阅时删。
 * 尽力而为：写失败只意味着下次试运行重新拉取一次。
 */
import { fileIo } from '@kit.CoreFileKit';
import { readFileText, writeFileAtomic } from '../../vpn/StartIntent';

export const SCRIPT_SAMPLES_DIR: string = 'script-samples';

export class ScriptSamples {
  private readonly dir: string;

  constructor(filesDir: string) {
    this.dir = filesDir + '/' + SCRIPT_SAMPLES_DIR;
  }

  /** 订阅 id → 文件名（只留 [A-Za-z0-9._-]，同 Android）。 */
  static fileName(id: string): string {
    return id.replace(new RegExp('[^A-Za-z0-9._-]', 'g'), '_') + '.yaml';
  }

  read(id: string): string | undefined {
    return readFileText(this.dir, ScriptSamples.fileName(id));
  }

  write(id: string, body: string): boolean {
    try {
      writeFileAtomic(this.dir, ScriptSamples.fileName(id), body);
      return true;
    } catch (e) {
      return false;
    }
  }

  delete(id: string): void {
    try {
      const p = this.dir + '/' + ScriptSamples.fileName(id);
      if (fileIo.accessSync(p)) {
        fileIo.unlinkSync(p);
      }
    } catch (e) {
      // 尽力而为
    }
  }
}
