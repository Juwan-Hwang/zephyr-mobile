export namespace resourceManager {
  interface RawFileDescriptor { fd: number; offset: number; length: number }
  interface ResourceManager {
    getRawFileListSync(path: string): Array<string>;
    getRawFdSync(path: string): RawFileDescriptor;
    closeRawFdSync(path: string): void;
  }
}
