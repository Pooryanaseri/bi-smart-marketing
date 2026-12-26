import QRCode from 'qrcode-terminal/vendor/QRCode';
// A5 at about 300 dpi. Render text separately from the QR modules and retain a four-module quiet zone.
export async function poster(url: string, store: string, title: string) {
  await document.fonts.ready;
  const canvas = document.createElement('canvas');
  canvas.width = 1748;
  canvas.height = 2480;
  const c = canvas.getContext('2d');
  if (!c) throw Error();
  const g = c.createLinearGradient(0, 0, 1748, 2480);
  g.addColorStop(0, '#083737');
  g.addColorStop(1, '#0e6356');
  c.fillStyle = g;
  c.fillRect(0, 0, 1748, 2480);
  c.strokeStyle = '#e7c68a';
  c.lineWidth = 4;
  c.strokeRect(70, 70, 1608, 2340);
  for (let i = 0; i < 18; i++) {
    c.strokeStyle = '#ffe0a029';
    c.beginPath();
    c.arc(874, 1280, 775 + i * 15, 0, Math.PI * 2);
    c.stroke();
  }
  c.textAlign = 'center';
  c.direction = 'rtl';
  const label = (text: string, y: number, size: number, color: string) => {
    c.fillStyle = color;
    c.font = 'bold ' + size + 'px Tahoma, Arial, sans-serif';
    c.fillText(text, 874, y, 1420);
  };
  label(store, 272, 74, '#ffdea6');
  label(title, 502, 102, '#ffffff');
  label('دوربین گوشی رو روی این کد بگیر', 653, 57, '#fff5db');
  const qr = new QRCode(0, 0);
  qr.addData(url);
  qr.make();
  const count = qr.getModuleCount(),
    side = Math.floor(1100 / (count + 8)),
    left = 874 - Math.floor((side * count) / 2);
  c.fillStyle = '#ffffff';
  c.fillRect(310, 770, 1128, 1128);
  c.fillStyle = '#062826';
  for (let i = 0; i < count; i++)
    for (let j = 0; j < count; j++)
      if (qr.isDark(i, j)) c.fillRect(left + j * side, 460 + left + i * side, side, side);
  label('قیمت‌ها رو ببین و انتخاب کن', 2095, 74, '#ffffff');
  label('برای دیدن کالاها نیازی به ثبت شماره نیست', 2240, 52, '#ffdea6');
  const blob = await new Promise<Blob>((resolve, reject) =>
    canvas.toBlob((b) => (b ? resolve(b) : reject(Error())), 'image/png'),
  );
  const link = document.createElement('a');
  link.download = 'kimia-A5.png';
  link.href = URL.createObjectURL(blob);
  link.click();
  setTimeout(() => URL.revokeObjectURL(link.href), 30000);
}
