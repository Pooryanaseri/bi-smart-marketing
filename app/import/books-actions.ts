'use server';

import { revalidatePath } from 'next/cache';
import type { PoolClient } from 'pg';
import { flashMessage } from '@/lib/flash';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { readSheet } from '@/lib/sheet.mjs';
import { parseDate } from '@/lib/sales-file.mjs';
import { BOOK_FIELDS, detectBookColumns, expenseAccountFor, guessKind, toExpenses, toPurchases } from '@/lib/books-file.mjs';
import { importBatch } from '@/modules/ingestion';
import { initBooks } from '@/modules/accounting';
import { FA_DIGITS, latinDigit } from '@/lib/digits.mjs';
import { faDate } from '@/lib/format';

/**
 * A purchases or an expenses file from accounting software -> the app's books (acc_purchase / acc_expense, 0061):
 * real purchase costs (moving average) and stock in, and the month's expenses, so profit is measured, not estimated.
 * Step 1 previews without storing; step 2 posts. Every document has a key from its content (re-importing the same
 * file posts nothing twice) and one that the books refuse (a locked period, …) is counted, not in the way of the rest.
 * Money: settled in the other software -> a clearing account «تسویه در نرم‌افزار حسابداری», or owed to the supplier.
 */
const MAX_BYTES = 5 * 1024 * 1024;
const MAX_DOCS = 5000;
const CHUNK = 150;
const CLEARING = 'تسویه در نرم‌افزار حسابداری';
type Kind = 'purchase' | 'expense';

export interface BooksState {
  error?: string; done?: boolean; fileName?: string; kind?: Kind; headers?: string[]; map?: Record<string, number>;
  unit?: 'rial' | 'toman'; pay?: 'clearing' | 'credit'; margin?: number; from?: string | null; opening?: string | null;
  docs?: number; lines?: number; total?: number; first?: string; last?: string; skipped?: Record<string, number>;
  suppliers?: number; newSuppliers?: number; newProducts?: number; accounts?: { name: string; count: number; amount: number }[];
  sample?: string[]; posted?: number; reused?: number; failed?: { reason: string; count: number }[];
}

const latin = (s: string) => s.replace(FA_DIGITS, latinDigit);

async function parse(formData: FormData) {
  const claims = await getSessionClaims('/import');
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند داده وارد کند.');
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
  const asked = String(formData.get('kind') ?? 'auto');
  const kind: Kind = asked === 'purchase' || asked === 'expense' ? asked : guessKind(rows);
  const cols = detectBookColumns(rows, kind);
  if (cols.headerRow < 0) throw new Error('سطر عنوان ستون‌ها پیدا نشد. ستون‌ها باید نام داشته باشند (مثل «تاریخ»، «نام کالا»، «تعداد»، «فی» یا «عنوان هزینه»، «مبلغ»).');
  for (const f of BOOK_FIELDS[kind]) {
    const v = formData.get(`map_${f}`);
    if (v === null || formData.get('kind_shown') !== kind) continue;     // corrections only for the kind they were made for
    if (v === '') delete cols.map[f]; else if (/^\d+$/.test(String(v)) && Number(v) < cols.headers.length) cols.map[f] = Number(v);
  }
  if (cols.map.date === undefined) throw new Error('ستون تاریخ پیدا نشد؛ از فهرست پایین ستون تاریخ را انتخاب کنید.');
  if (kind === 'purchase' && cols.map.product === undefined && cols.map.sku === undefined) throw new Error('ستون نام یا کد کالا پیدا نشد؛ از فهرست پایین انتخاب کنید.');
  if (kind === 'expense' && cols.map.amount === undefined) throw new Error('ستون مبلغ پیدا نشد؛ از فهرست پایین انتخاب کنید.');
  const unit = formData.get('unit') === 'toman' ? 'toman' as const : 'rial' as const;
  const pay = formData.get('pay') === 'credit' ? 'credit' as const : 'clearing' as const;
  const margin = Math.min(90, Math.max(1, Number(latin(String(formData.get('margin') ?? '30'))) || 30));
  const fromRaw = String(formData.get('from') ?? '').trim();
  const from = fromRaw ? parseDate(fromRaw) : null;
  if (fromRaw && !from) throw new Error('تاریخ «از» خوانا نیست؛ مثل ۱۴۰۵/۰۱/۰۱ بنویسید.');
  const p = kind === 'purchase' ? toPurchases(rows, cols, { unit, from }) : null;
  const e = kind === 'expense' ? toExpenses(rows, cols, { unit, from }) : null;
  const docs = p?.purchases.length ?? e!.expenses.length;
  if (docs === 0) throw new Error('هیچ ردیف قابل‌خواندنی پیدا نشد. ستون‌ها و تاریخ «از» را بررسی کنید.');
  if (docs > MAX_DOCS) throw new Error(`بیش از ${MAX_DOCS.toLocaleString('fa-IR')} سند؛ فایل را تقسیم کنید.`);
  return { claims, file, kind, cols, unit, pay, margin, from, purchases: p?.purchases ?? [], expenses: e?.expenses ?? [], skipped: (p ?? e)!.skipped };
}
type Parsed = Awaited<ReturnType<typeof parse>>;

const purchaseTotal = (d: Parsed['purchases'][number]) => Math.round(d.items.reduce((s, i) => s + i.quantity * i.unit_cost, 0)) + d.tax;

/** What the store already has: suppliers, product codes, expense accounts, the opening-balance date. */
async function known(db: PoolClient, p: Parsed) {
  const skus = [...new Set(p.purchases.flatMap((d) => d.items.map((i) => i.sku)))];
  const products = new Map<string, string>((await db.query('SELECT sku, id FROM public.products WHERE sku = ANY($1::text[])', [skus])).rows.map((r) => [r.sku, r.id]));
  const suppliers = new Map<string, string>((await db.query('SELECT name, id FROM public.suppliers WHERE active')).rows.map((r) => [r.name.trim(), r.id]));
  const accounts = new Map<string, string>((await db.query("SELECT name, id FROM public.acc_accounts WHERE kind = 'expense' AND active ORDER BY code")).rows.map((r) => [r.name.trim(), r.id]));
  const opening = (await db.query("SELECT min(entry_date)::text AS d FROM public.acc_entries WHERE kind = 'opening'")).rows[0]?.d ?? null;
  return { products, suppliers, accounts, opening };
}

function summary(p: Parsed, k: Awaited<ReturnType<typeof known>>): BooksState {
  const dates = (p.kind === 'purchase' ? p.purchases : p.expenses).map((d) => d.date).sort();
  const base: BooksState = {
    fileName: p.file.name, kind: p.kind, headers: p.cols.headers, map: p.cols.map, unit: p.unit, pay: p.pay, margin: p.margin,
    from: p.from, opening: k.opening, first: dates[0], last: dates.at(-1), skipped: p.skipped,
  };
  if (p.kind === 'purchase') {
    const sups = new Set(p.purchases.map((d) => d.supplier));
    const newSkus = new Set(p.purchases.flatMap((d) => d.items.map((i) => i.sku)).filter((s) => !k.products.has(s)));
    return { ...base, docs: p.purchases.length, lines: p.purchases.reduce((s, d) => s + d.items.length, 0),
      total: p.purchases.reduce((s, d) => s + purchaseTotal(d), 0), suppliers: sups.size,
      newSuppliers: [...sups].filter((s) => !k.suppliers.has(s)).length, newProducts: newSkus.size,
      sample: p.purchases.slice(0, 4).map((d) => `${faDate(d.date)} · ${d.supplier}${d.reference ? ` · فاکتور ${Number(d.reference) ? Number(d.reference).toLocaleString('fa-IR', { useGrouping: false }) : d.reference}` : ''} · ${d.items.length.toLocaleString('fa-IR')} قلم · ${purchaseTotal(d).toLocaleString('fa-IR')} تومان`) };
  }
  const by = new Map<string, { count: number; amount: number }>();
  for (const x of p.expenses) {
    const a = expenseAccountFor(x.title, [...k.accounts.keys()]);
    const v = by.get(a) ?? { count: 0, amount: 0 };
    by.set(a, { count: v.count + 1, amount: v.amount + x.amount });
  }
  return { ...base, docs: p.expenses.length, lines: p.expenses.length, total: p.expenses.reduce((s, x) => s + x.amount, 0),
    accounts: [...by].map(([name, v]) => ({ name, ...v })).sort((a, b) => b.amount - a.amount),
    sample: p.expenses.slice(0, 4).map((x) => `${faDate(x.date)} · ${x.title} · ${x.amount.toLocaleString('fa-IR')} تومان`) };
}

const fail = (e: unknown, p: Parsed['kind']) => {
  const m = String((e as Error)?.message ?? '');
  if (/lock/i.test(m)) return 'در دوره قفل‌شده دفاتر';
  if (/paid more|amount must be positive|invalid quantity/i.test(m)) return 'مبلغ یا تعداد نامعتبر';
  if (/unknown product/i.test(m)) return 'کالا پیدا نشد';
  return p === 'purchase' ? 'خطای ثبت خرید' : 'خطای ثبت هزینه';
};

export async function previewBooksFileAction(_prev: BooksState | null, formData: FormData): Promise<BooksState> {
  try {
    const p = await parse(formData);
    return summary(p, await withTenant(p.claims, (db) => known(db, p)));
  } catch (e) {
    return { error: e instanceof Error && /[؀-ۿ]/.test(e.message) ? e.message : flashMessage(e) };
  }
}

export async function importBooksFileAction(_prev: BooksState | null, formData: FormData): Promise<BooksState> {
  try {
    const p = await parse(formData);
    // the chart of accounts, the clearing account, suppliers, new products and expense accounts, once
    const setup = await withTenant(p.claims, async (db) => {
      await initBooks(db);
      const k = await known(db, p);
      let clearing: string | null = null;
      if (p.pay === 'clearing' || p.kind === 'expense') {
        clearing = (await db.query("SELECT id FROM public.acc_accounts WHERE kind = 'bank' AND name = $1 LIMIT 1", [CLEARING])).rows[0]?.id
          ?? (await db.query("SELECT public.acc_create_account('bank', $1) AS id", [CLEARING])).rows[0].id;
      }
      if (p.kind === 'purchase') {
        for (const s of new Set(p.purchases.map((d) => d.supplier))) {
          if (!k.suppliers.has(s)) k.suppliers.set(s, (await db.query('SELECT public.acc_create_supplier($1) AS id', [s])).rows[0].id);
        }
        // products the store does not have yet: the cost from the file, a sale price from the owner's margin (editable later)
        const fresh = new Map<string, { sku: string; name: string; cost_price: number; sale_price: number; currency: string }>();
        for (const d of p.purchases) for (const i of d.items) {
          if (!k.products.has(i.sku)) fresh.set(i.sku, { sku: i.sku, name: i.name, cost_price: i.unit_cost, sale_price: Math.round(i.unit_cost / (1 - p.margin / 100)), currency: 'IRT' });
        }
        const rows = [...fresh.values()];
        for (let i = 0; i < rows.length; i += 2000) await importBatch(db, 'products', `books-products-${p.purchases[0].key}-${i}`, rows.slice(i, i + 2000));
        if (rows.length) {
          for (const r of (await db.query('SELECT sku, id FROM public.products WHERE sku = ANY($1::text[])', [rows.map((x) => x.sku)])).rows) k.products.set(r.sku, r.id);
        }
      } else {
        for (const name of new Set(p.expenses.map((x) => expenseAccountFor(x.title, [...k.accounts.keys()])))) {
          if (!k.accounts.has(name)) k.accounts.set(name, (await db.query("SELECT public.acc_create_account('expense', $1) AS id", [name])).rows[0].id);
        }
      }
      return { ...k, clearing, accountNames: [...k.accounts.keys()] };
    });
    let posted = 0, reused = 0;
    const failed = new Map<string, number>();
    const docs: { key: string }[] = p.kind === 'purchase' ? p.purchases : p.expenses;
    for (let i = 0; i < docs.length; i += CHUNK) {
      await withTenant(p.claims, async (db) => {
        for (const d of docs.slice(i, i + CHUNK)) {
          await db.query('SAVEPOINT doc');
          try {
            if (p.kind === 'purchase') {
              const x = d as Parsed['purchases'][number];
              const items = x.items.map((it) => ({ product_id: setup.products.get(it.sku), quantity: it.quantity, unit_cost: it.unit_cost }));
              if (items.some((it) => !it.product_id)) throw new Error('unknown product');
              const r = (await db.query('SELECT public.acc_purchase($1::jsonb) AS r', [JSON.stringify({
                idempotency_key: x.key, date: x.date, supplier_id: setup.suppliers.get(x.supplier), reference: x.reference, tax: x.tax, items,
                note: 'از فایل نرم‌افزار حسابداری',
                payments: p.pay === 'clearing' ? [{ account_id: setup.clearing, amount: purchaseTotal(x) }] : [],
              })])).rows[0].r;
              if (r.reused) reused++; else posted++;
            } else {
              const x = d as Parsed['expenses'][number];
              const before = (await db.query("SELECT 1 FROM public.acc_entries WHERE idempotency_key = $1", [`expense:${x.key}`])).rowCount;
              await db.query('SELECT public.acc_expense($1::jsonb)', [JSON.stringify({
                idempotency_key: x.key, date: x.date, account_id: setup.accounts.get(expenseAccountFor(x.title, setup.accountNames)),
                amount: x.amount, paid_from: setup.clearing, note: x.note ? `${x.title} - ${x.note}` : x.title,
              })]);
              if (before) reused++; else posted++;
            }
            await db.query('RELEASE SAVEPOINT doc');
          } catch (e) {
            await db.query('ROLLBACK TO SAVEPOINT doc');
            const why = fail(e, p.kind);
            failed.set(why, (failed.get(why) ?? 0) + 1);
          }
        }
      });
    }
    revalidatePath('/import');
    revalidatePath('/accounting');
    revalidatePath('/');
    return { ...summary(p, setup), done: true, posted, reused, failed: [...failed].map(([reason, count]) => ({ reason, count })) };
  } catch (e) {
    return { error: e instanceof Error && /[؀-ۿ]/.test(e.message) ? e.message : flashMessage(e) };
  }
}
