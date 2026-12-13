'use server';

import { createHash } from 'node:crypto';
import { revalidatePath } from 'next/cache';
import { flashMessage } from '@/lib/flash';
import { canPrepare, getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { readSheet } from '@/lib/sheet.mjs';
import { detectColumns, FIELDS, toImports, toLines, type SalesField, type Skipped } from '@/lib/sales-file.mjs';
import { importBatch, previewImport, type ImportSummary } from '@/modules/ingestion';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';

/**
 * One sales file from accounting software (xlsx or csv) -> products, customers and invoices (the usual imports, one
 * after the other, each idempotent by its content). Step 1 previews without storing; step 2 sends the same file again.
 */
const MAX_BYTES = 5 * 1024 * 1024;
const MAX_LINES = 50000;
const CHUNK = 2000;

export interface SalesState {
  error?: string; done?: boolean;
  fileName?: string; headers?: string[]; map?: Partial<Record<SalesField, number>>; unit?: 'rial' | 'toman'; margin?: number;
  lines?: number; invoices?: number; customers?: number; products?: number; estimatedCost?: number; from?: string; to?: string; revenue?: number;
  skipped?: Skipped; productIssues?: number; customerIssues?: number;
  results?: { kind: string; summary: ImportSummary }[];
  sample?: { date: string; product: string; quantity: number; unitPrice: number; customer: string | null }[];
}

async function parse(formData: FormData) {
  const claims = await getSessionClaims('/import');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه می‌تواند داده وارد کند.');
  const file = formData.get('file');
  if (!(file instanceof File) || file.size === 0) throw new Error('فایل را انتخاب کنید.');
  if (file.size > MAX_BYTES) throw new Error('فایل از ۵ مگابایت بزرگ‌تر است؛ آن را به چند فایل (مثلاً هر سال جدا) تقسیم کنید.');
  let rows: string[][];
  try {
    rows = readSheet(Buffer.from(await file.arrayBuffer()), file.name);
  } catch (e) {
    throw new Error((e as Error).message === 'old_xls'
      ? 'فایل xls قدیمی است. در اکسل «ذخیره با نام» را بزنید و xlsx یا CSV (UTF-8) انتخاب کنید.'
      : 'فایل خوانا نیست. خروجی اکسل (xlsx) یا CSV با UTF-8 بفرستید.');
  }
  const cols = detectColumns(rows);
  if (cols.headerRow < 0) throw new Error('سطر عنوان ستون‌ها پیدا نشد. ستون‌ها باید نام داشته باشند (مثل «تاریخ»، «نام کالا»، «تعداد»، «فی»).');
  // the owner's corrections: map_<field> = column index, or empty for «none»
  for (const f of FIELDS) {
    const v = formData.get(`map_${f}`);
    if (v === null) continue;
    if (v === '') delete cols.map[f]; else if (/^\d+$/.test(String(v)) && Number(v) < cols.headers.length) cols.map[f] = Number(v);
  }
  if (cols.map.date === undefined) throw new Error('ستون تاریخ پیدا نشد؛ از فهرست پایین ستون تاریخ را انتخاب کنید.');
  if (cols.map.product === undefined && cols.map.sku === undefined) throw new Error('ستون نام یا کد کالا پیدا نشد؛ از فهرست پایین انتخاب کنید.');
  const unit = formData.get('unit') === 'toman' ? 'toman' as const : 'rial' as const;
  const margin = Math.min(90, Math.max(1, Number(String(formData.get('margin') ?? '30').replace(FA_DIGITS, latinDigit)) || 30));
  const { lines, skipped } = toLines(rows, cols, { unit });
  if (lines.length === 0) throw new Error('هیچ ردیف فروش قابل‌خواندنی پیدا نشد. ستون‌ها را در فهرست پایین بررسی کنید.');
  if (lines.length > MAX_LINES) throw new Error(`بیش از ${MAX_LINES.toLocaleString('fa-IR')} ردیف؛ فایل را تقسیم کنید.`);
  const imp = toImports(lines, { marginPct: margin });
  const dates = lines.map((l) => l.date).sort();
  return { claims, file, cols, unit, margin, lines, skipped, imp, from: dates[0], to: dates.at(-1),
    revenue: lines.reduce((a, l) => a + l.quantity * l.unitPrice - l.discount, 0) };
}

const base = (p: Awaited<ReturnType<typeof parse>>): SalesState => ({
  fileName: p.file.name, headers: p.cols.headers, map: p.cols.map, unit: p.unit, margin: p.margin,
  lines: p.lines.length, invoices: p.imp.invoices.length, customers: p.imp.customers.length, products: p.imp.products.length,
  estimatedCost: p.imp.estimatedCost, from: p.from, to: p.to, revenue: Math.round(p.revenue), skipped: p.skipped,
  sample: p.lines.slice(0, 5).map((l) => ({ date: l.date, product: l.product, quantity: l.quantity, unitPrice: l.unitPrice, customer: l.customer })),
});

export async function previewSalesFileAction(_prev: SalesState | null, formData: FormData): Promise<SalesState> {
  try {
    const p = await parse(formData);
    const pr = await withTenant(p.claims, async (db) => ({
      products: await previewImport(db, 'products', p.imp.products.slice(0, 5000)),
      customers: p.imp.customers.length ? await previewImport(db, 'customers', p.imp.customers.slice(0, 5000)) : null,
    }));
    return { ...base(p), productIssues: pr.products.summary.rejected, customerIssues: pr.customers?.summary.rejected ?? 0 };
  } catch (e) {
    return { error: e instanceof Error && /[؀-ۿ]/.test(e.message) ? e.message : flashMessage(e) };
  }
}

export async function importSalesFileAction(_prev: SalesState | null, formData: FormData): Promise<SalesState> {
  try {
    const p = await parse(formData);
    const results: { kind: string; summary: ImportSummary }[] = [];
    const run = async (kind: 'products' | 'customers' | 'invoices', rows: unknown[]) => {
      for (let i = 0; i < rows.length; i += CHUNK) {
        const part = rows.slice(i, i + CHUNK);
        const key = `sales-${kind}-${createHash('sha256').update(JSON.stringify(part)).digest('hex').slice(0, 40)}`;
        results.push({ kind, summary: await withTenant(p.claims, (db) => importBatch(db, kind, key, part)) });
      }
    };
    // products and customers first: the invoices refer to them
    await run('products', p.imp.products);
    await run('customers', p.imp.customers);
    await run('invoices', p.imp.invoices);
    revalidatePath('/import');
    revalidatePath('/');
    return { ...base(p), done: true, results };
  } catch (e) {
    return { error: e instanceof Error && /[؀-ۿ]/.test(e.message) ? e.message : flashMessage(e) };
  }
}
