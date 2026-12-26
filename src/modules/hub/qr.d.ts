declare module 'qrcode-terminal/vendor/QRCode' {
  export default class QRCode {
    constructor(version: number, level: number);
    addData(url: string): void;
    make(): void;
    getModuleCount(): number;
    isDark(i: number, j: number): boolean;
  }
}
