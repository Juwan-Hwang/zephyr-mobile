export namespace cryptoFramework {
  interface DataBlob { data: Uint8Array }
  interface Random { generateRandomSync(len: number): DataBlob }
  function createRandom(): Random;
}
