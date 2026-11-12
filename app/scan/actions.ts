'use server';

import { createHash } from 'node:crypto';
import { headers } from 'next/headers';
import { readSheet } from '@/lib/sheet.mjs';
import { detectColumns, toLines, type Skipped } from '@/lib/sales-file.mjs';
import { scanLines, type ScanReport } from '@/lib/scan.mjs';

/** The free scan: the file is read in memory and answered; nothing of it is stored or logged. */
export interface ScanState { error?: string; report?: ScanReport; skipped?: Skipped; lines?: number; fileName?: string }

const MAX_BYTES = 5 * 1024 * 1024;
// 0197: a public upload: at most 20 scans an hour from one address (in memory, the address hashed; nothing kept)
const LIMIT = 20, WINDOW_MS = 3600_000;
const seen = new Map<string, { n: number; reset: number }>();
async function tooMany(): Promise<boolean> {
  const ip = (await headers()).get('x-forwarded-for')?.split(',')[0]?.trim() || 'local';
  const k = createHash('sha256').update(ip).digest('hex').slice(0, 16), now = Date.now();
  if (seen.size > 10_000) for (const [x, v] of seen) if (v.reset < now) seen.delete(x);
  const b = seen.get(k);
  if (!b || b.reset < now) { seen.set(k, { n: 1, reset: now + WINDOW_MS }); return false; }
  return ++b.n > LIMIT;
}

export async function scanAction(_prev: ScanState | null, formData: FormData): Promise<ScanState> {
  if (await tooMany()) return { error: 'تعداد اسکن‌ها از این نشانی زیاد بود؛ یک ساعت دیگر دوباره امتحان کنید.' };
  const file = formData.get('file');
  if (!(file instanceof File) || file.size === 0) return { error: 'فایل فروش را انتخاب کنید.' };
  if (file.size > MAX_BYTES) return { error: 'فایل از ۵ مگابایت بزرگ‌تر است؛ فروش یک سال اخیر کافی است.' };
  let rows: string[][];
  try {
    rows = readSheet(Buffer.from(await file.arrayBuffer()), file.name);
  } catch (e) {
    return { error: (e as Error).message === 'old_xls'
      ? 'فایل xls قدیمی است. در اکسل «ذخیره با نام» را بزنید و xlsx یا CSV انتخاب کنید.'
      : 'فایل خوانا نیست. خروجی اکسل (xlsx) یا CSV بفرستید.' };
  }
  const cols = detectColumns(rows);
  if (cols.headerRow < 0 || cols.map.date === undefined || (cols.map.product === undefined && cols.map.sku === undefined)) {
    return { error: 'ستون‌های «تاریخ» و «نام کالا» پیدا نشد. سطر اول فایل باید نام ستون‌ها باشد (مثل تاریخ، نام کالا، تعداد، فی، نام مشتری، موبایل).' };
  }
  const { lines, skipped } = toLines(rows, cols, { unit: formData.get('unit') === 'toman' ? 'toman' : 'rial' });
  if (lines.length < 10) return { error: 'ردیف فروش کافی پیدا نشد (دست‌کم ۱۰ ردیف لازم است).' };
  if (lines.length > 100000) return { error: 'فایل بیش از ۱۰۰ هزار ردیف دارد؛ فروش یک سال اخیر کافی است.' };
  return { report: scanLines(lines) ?? undefined, skipped, lines: lines.length, fileName: file.name };
}
