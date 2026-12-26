import type { Slide } from '@/modules/studio/copy';
export const formats = { post: 1350, story: 1920, square: 1080 };
export const looks = { arc: 'طاق طلایی', page: 'مجله', night: 'تمام‌صفحه', medallion: 'شمسه' };
export const colors = {
  jade: ['#073d39', '#ffeed0', '#f2bf75'],
  berry: ['#582039', '#fff1e0', '#fcae9c'],
  blue: ['#152c56', '#e5f3ff', '#92e5e9'],
  ink: ['#282422', '#fcf5e8', '#e5b582'],
};
export type Art = Slide & {
  brand: string;
  price: string;
  look: keyof typeof looks;
  format: keyof typeof formats;
  palette: keyof typeof colors;
  photo: HTMLImageElement | null;
  logo: HTMLImageElement | null;
  zoom: number;
  x: number;
  y: number;
  series: number;
};
type C = CanvasRenderingContext2D;
export async function picture(file: File) {
  if (!['image/jpeg', 'image/webp', 'image/png'].includes(file.type) || file.size > 12 * 1024 * 1024)
    throw Error();
  const url = URL.createObjectURL(file);
  try {
    const img = new Image();
    img.src = url;
    await img.decode();
    if (!img.width || !img.height || img.width * img.height > 40000000) throw Error();
    return img;
  } finally {
    URL.revokeObjectURL(url);
  }
}
function artLines(c: C, cx: number, cy: number, r: number, accent: string) {
  c.save();
  c.translate(cx, cy);
  c.lineWidth = 1.6;
  const gl = c.createLinearGradient(-r, 0, r, r);
  gl.addColorStop(0, accent);
  gl.addColorStop(0.4, '#fff6df');
  gl.addColorStop(0.65, accent);
  gl.addColorStop(1, '#ffffff60');
  c.strokeStyle = gl;
  for (let i = 0; i < 80; i++) {
    c.rotate(Math.PI / 40);
    c.globalAlpha = 0.35 + 0.33 * Math.pow(Math.sin((i * Math.PI) / 10), 2);
    c.beginPath();
    c.ellipse(
      0,
      -r * 0.51,
      r * (0.105 + 0.065 * Math.sin((i * Math.PI) / 5)),
      r * (0.39 + 0.08 * Math.cos((i * Math.PI) / 5)),
      0,
      0,
      Math.PI * 2,
    );
    c.stroke();
  }
  for (const rr of [0.07, 0.1, 0.76, 1, 1.025]) {
    c.beginPath();
    c.arc(0, 0, r * rr, 0, 2 * Math.PI);
    c.stroke();
  }
  c.restore();
}
export async function paint(canvas: HTMLCanvasElement, d: Art) {
  await Promise.all(['800 80px Estedad', '500 36px Vazirmatn'].map((s) => document.fonts.load(s, 'کیمیا')));
  const H = formats[d.format],
    story = H === 1920,
    square = H === 1080;
  canvas.width = 1080;
  canvas.height = H;
  const c = canvas.getContext('2d')!;
  c.direction = 'rtl';
  c.textBaseline = 'middle';
  const [ink, paper, gold] = colors[d.palette],
    light = d.look === 'page',
    full = d.look === 'night',
    fg = light ? ink : paper,
    accent = light ? ink : gold;
  let fits = true;
  function txt(
    str: string,
    x: number,
    y: number,
    width: number,
    size: number,
    count: number,
    color: string,
    align: 'center' | 'right' = 'center',
    weight = 800,
  ) {
    const s = str.trim();
    if (!s) return;
    c.save();
    c.textAlign = align;
    c.fillStyle = color;
    let lines: string[] = [];
    for (; size >= 28; size -= 2) {
      c.font = weight + ' ' + size + 'px ' + (weight >= 700 ? 'Estedad' : 'Vazirmatn');
      lines = [''];
      for (const w of s.split(/\s+/)) {
        const i = lines.length - 1,
          whole = lines[i] ? lines[i] + ' ' + w : w;
        if (!lines[i] || c.measureText(whole).width <= width) lines[i] = whole;
        else lines.push(w);
      }
      if (
        (lines.length === 1 || size <= (square ? 42 : 54)) &&
        lines.length <= count &&
        lines.every((l) => c.measureText(l).width <= width)
      )
        break;
    }
    if (size < 28) {
      fits = false;
      size = 28;
    }
    lines
      .slice(0, count)
      .forEach((l, i) =>
        c.fillText(l, x, y + (i - (Math.min(lines.length, count) - 1) / 2) * size * 1.45, width),
      );
    c.restore();
  }
  function rect(x: number, y: number, w: number, h: number, r: number, fill: string) {
    c.fillStyle = fill;
    c.beginPath();
    c.roundRect(x, y, w, h, r);
    c.fill();
  }
  function stroke(x: number, y: number, w: number, h: number) {
    c.strokeStyle = accent + '88';
    c.lineWidth = 2;
    c.strokeRect(x, y, w, h);
  }
  function sparkle(x: number, y: number, r: number) {
    c.save();
    c.translate(x, y);
    c.fillStyle = accent;
    c.beginPath();
    c.moveTo(0, -r);
    for (let i = 0; i < 4; i++) {
      c.quadraticCurveTo(0, 0, r, 0);
      c.rotate(Math.PI / 2);
    }
    c.fill();
    c.restore();
  }
  function image(x: number, y: number, w: number, h: number) {
    c.save();
    c.clip();
    if (d.photo) {
      const img = d.photo,
        s = (Math.max(w / img.width, h / img.height) * d.zoom) / 100;
      const iw = img.width * s,
        ih = img.height * s;
      c.drawImage(img, x + ((w - iw) * d.x) / 100, y + ((h - ih) * d.y) / 100, iw, ih);
    } else {
      const bg = c.createRadialGradient(x + w * 0.7, y + h * 0.35, 0, x + w * 0.52, y + h * 0.53, w * 0.76);
      bg.addColorStop(0, ink);
      bg.addColorStop(0.7, ink);
      bg.addColorStop(1, '#000');
      c.fillStyle = bg;
      c.fillRect(x, y, w, h);
      if (light) {
        artLines(c, x + w * 0.24, y + h * 0.32, h * 0.67, gold);
        artLines(c, x + w * 0.83, y + h * 0.96, h * 0.53, gold);
      } else if (full) {
        for (let j = 0; j < 52; j++) {
          c.beginPath();
          c.strokeStyle = gold + '88';
          c.lineWidth = 2;
          c.moveTo(-50, H * 0.32 + j * 9);
          c.bezierCurveTo(560, H * 0.08 + j * 3, 418, H * 0.8 - j * 4, 1140, H * 0.25 + j * 9);
          c.stroke();
        }
      } else artLines(c, x + w / 2, y + h * 0.52, Math.min(w * 0.46, h * 0.445), gold);
    }
    c.restore();
  }
  const top = story ? 276 : 92,
    bottom = H - (story ? 330 : 96);
  const bg = c.createLinearGradient(0, 0, 1080, H);
  bg.addColorStop(0, light ? paper : ink);
  bg.addColorStop(1, light ? '#fff' : ink);
  c.fillStyle = bg;
  c.fillRect(0, 0, 1080, H);
  if (full) {
    c.beginPath();
    c.rect(0, 0, 1080, H);
    image(0, 0, 1080, H);
    const veil = c.createLinearGradient(0, 0, 0, H);
    veil.addColorStop(0, '#000c');
    veil.addColorStop(0.34, '#0001');
    veil.addColorStop(0.57, '#000a');
    veil.addColorStop(0.82, '#000e');
    veil.addColorStop(1, '#000e');
    c.fillStyle = veil;
    c.fillRect(0, 0, 1080, H);
    stroke(42, 44, 996, H - 88);
  } else if (d.look === 'medallion') {
    const y = top + 80,
      h = bottom - (square ? 368 : 443) - y,
      r = Math.min(355, h * 0.47),
      cy = y + h / 2;
    c.save();
    c.translate(540, cy);
    for (let i = 0; i < 32; i++) {
      c.rotate(Math.PI / 16);
      c.beginPath();
      c.moveTo(r, 0);
      c.bezierCurveTo(r * 1.14, -r * 0.12, r * 1.23, r * 0.04, r * 1.36, 0);
      c.quadraticCurveTo(r * 1.16, r * 0.16, r, 0);
      c.strokeStyle = gold + '99';
      c.lineWidth = 2;
      c.stroke();
    }
    c.restore();
    c.beginPath();
    c.arc(540, cy, r, 0, Math.PI * 2);
    image(540 - r, cy - r, 2 * r, 2 * r);
    c.beginPath();
    c.arc(540, cy, r + 6, 0, Math.PI * 2);
    c.strokeStyle = gold;
    c.lineWidth = 3;
    c.stroke();
    sparkle(540 - r * 1.5, cy, 20);
    sparkle(540 + r * 1.5, cy, 20);
  } else if (light) {
    const start = top + 100,
      end = bottom - (square ? 366 : 450);
    c.beginPath();
    c.rect(66, start, 948, end - start);
    image(66, start, 948, end - start);
    stroke(82, start - 16, 948, end - start);
    sparkle(87, top, 27);
  } else {
    const y = top + 80,
      h = bottom - (square ? 368 : 443) - y,
      w = Math.min(786, h * 1.39),
      x = (1080 - w) / 2;
    for (let i = 0; i < 20; i++) {
      c.lineWidth = 1;
      c.strokeStyle = gold + '35';
      c.beginPath();
      c.ellipse(540, y + h * 0.9, w * 0.65 + i * 20, h * 0.43 + i * 7, 0, Math.PI, 2 * Math.PI);
      c.stroke();
    }
    c.beginPath();
    c.roundRect(x, y, w, h, [w / 2, w / 2, 18, 18]);
    image(x, y, w, h);
    c.beginPath();
    c.roundRect(x - 14, y - 14, w + 28, h + 28, [w / 2 + 14, w / 2 + 14, 24, 24]);
    c.strokeStyle = gold;
    c.lineWidth = 2;
    c.stroke();
    sparkle(x - 40, y + h * 0.28, 24);
    sparkle(x + w + 28, y + h * 0.76, 35);
  }
  if (d.logo) {
    const s = Math.min(118 / d.logo.width, 85 / d.logo.height),
      w = d.logo.width * s,
      h = d.logo.height * s;
    if (full) rect(819, top - 49, 152, 98, 15, '#ffffffdd');
    c.drawImage(d.logo, 895 - w / 2, top - h / 2, w, h);
  }
  txt(
    d.brand,
    light ? (d.logo ? 786 : 996) : 540,
    top,
    d.logo ? 535 : 790,
    44,
    1,
    fg,
    light ? 'right' : 'center',
    700,
  );
  if (!light) {
    sparkle(106, top, 22);
    if (!d.logo) sparkle(974, top, 22);
  }
  if (d.series)
    for (let i = 0; i < 3; i++)
      rect(590 - i * 84, top - 66, 68, 6, 3, i === d.series - 1 ? accent : accent + '55');
  const right = light || full,
    x = right ? 988 : 540,
    align = right ? 'right' : 'center';
  const head = bottom - (square ? 259 : 316),
    sub = bottom - (square ? 123 : 146);
  txt(d.headline, x, head, 894, square ? 67 : 82, 2, fg, align);
  txt(d.body, x, sub, 890, square ? 36 : 42, 2, fg, align, 500);
  if (d.price) {
    txt(d.price, 984, bottom, 460, 43, 1, accent, 'right', 700);
  }
  const cx = d.price ? 303 : 540,
    w = d.price ? 450 : 640;
  rect(cx - w / 2, bottom - 47, w, 94, 47, light ? ink : gold);
  txt(d.cta, cx, bottom, w - 48, 40, 1, light ? paper : ink, 'center', 700);
  return fits;
}
