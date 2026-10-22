// Data Ingestion & Validation — public contract of the module (GR-02, PDF §4).
// All validation lives in SQL (public.import_batch); this module only moves rows.
import type { PoolClient } from 'pg';
import type { ImportKind } from './csv.mjs';

export interface ImportSummary {
  batch_id: string; kind: ImportKind; rows: number; inserted: number; updated: number; skipped: number;
  rejected: number; warnings: number; status: 'completed' | 'completed_with_errors'; reused: boolean;
}
export interface ImportBatch { id: string; kind: ImportKind; status: string; summary: ImportSummary | null; startedAt: string; finishedAt: string | null }
export interface ImportIssue { rowNumber: number; recordKey: string | null; severity: 'error' | 'warning'; code: string; field: string | null; value: string | null }
export interface DataQuality {
  products_without_cost: number; products_negative_margin: number; invoices_total_mismatch: number;
  invoices_without_items: number; customers_without_contact: number; last_purchase_at: string | null;
  last_import: { kind: ImportKind; status: string; finished_at: string; rejected: number; warnings: number } | null;
  open_import_errors: number;
}

export async function importBatch(db: PoolClient, kind: ImportKind, key: string, rows: unknown[]): Promise<ImportSummary> {
  // A full file (5,000 rows) and its ledger posting at commit take 12 + 31 s on a 300k-invoice store (measured): this transaction
  // gets 5 minutes per statement instead of the pool's default limit (src/lib/db.ts).
  await db.query("SET LOCAL statement_timeout = '300s'");
  const { rows: r } = await db.query('SELECT public.import_batch($1, $2, $3::jsonb) AS r', [kind, key, JSON.stringify(rows)]);
  return r[0].r;
}

export async function getRecentBatches(db: PoolClient, limit = 10): Promise<ImportBatch[]> {
  const { rows } = await db.query(
    'SELECT id, kind, status, summary, started_at, finished_at FROM public.import_batches ORDER BY started_at DESC LIMIT $1', [limit]);
  return rows.map((b) => ({ id: b.id, kind: b.kind, status: b.status, summary: b.summary,
    startedAt: new Date(b.started_at).toISOString(), finishedAt: b.finished_at ? new Date(b.finished_at).toISOString() : null }));
}

export async function getBatchIssues(db: PoolClient, batchId: string, limit = 200): Promise<ImportIssue[]> {
  const { rows } = await db.query(
    `SELECT row_number, record_key, severity, code, field, value_preview FROM public.import_errors
      WHERE batch_id = $1 ORDER BY row_number, severity, code LIMIT $2`, [batchId, limit]);
  return rows.map((i) => ({ rowNumber: i.row_number, recordKey: i.record_key, severity: i.severity, code: i.code, field: i.field, value: i.value_preview }));
}

export async function getDataQuality(db: PoolClient): Promise<DataQuality> {
  const { rows } = await db.query('SELECT public.data_quality_summary() AS s');
  return rows[0].s;
}

export const KIND_LABEL: Record<ImportKind, string> = { customers: 'مشتریان', products: 'کالاها', invoices: 'فاکتورها' };

export const ISSUE_LABEL: Record<string, string> = {
  missing_code: 'کد مشتری خالی است', duplicate_in_batch: 'این کلید در همین فایل تکرار شده است (ردیف اول نگه داشته شد)',
  invalid_phone: 'شماره موبایل معتبر ایرانی نیست؛ خالی ماند', invalid_email: 'ایمیل معتبر نیست؛ خالی ماند',
  invalid_birth_date: 'تاریخ تولد نامعتبر است (فرمت میلادی YYYY-MM-DD)', possible_duplicate_customer: 'مشتری دیگری با همین موبایل هست؛ ادغام نشد، بررسی کنید',
  erased_customer_skipped: 'داده این مشتری قبلاً حذف شده؛ ردیف نادیده گرفته شد', consent_not_granted_by_import: 'رضایت با فایل ورودی برنمی‌گردد؛ فقط مالک با مدرک می‌تواند',
  missing_sku: 'کد کالا خالی است', missing_name: 'نام کالا خالی است', missing_cost: 'بهای تمام‌شده نیست؛ بدون آن سود محاسبه‌پذیر نیست',
  missing_price: 'قیمت فروش نیست', invalid_amount: 'مبلغ عدد معتبر نیست', invalid_season: 'فصل شناخته‌شده نیست',
  negative_margin: 'قیمت فروش کمتر از بهای تمام‌شده است', unsupported_currency: 'واحد پول پشتیبانی نمی‌شود (فقط ریال/تومان)',
  missing_order_number: 'شماره فاکتور خالی است', invalid_status: 'وضعیت فاکتور شناخته‌شده نیست', invalid_date: 'تاریخ خرید نامعتبر است',
  future_date: 'تاریخ خرید در آینده است', unknown_customer: 'مشتری با این کد پیدا نشد', missing_items: 'فاکتور ردیف کالا ندارد',
  unknown_product: 'کالا با این کد پیدا نشد', invalid_quantity: 'تعداد باید عدد صحیح مثبت باشد', invalid_discount: 'تخفیف بیشتر از مبلغ است',
  inactive_product: 'کالا غیرفعال است', total_mismatch: 'جمع کل فایل با جمع محاسبه‌شده نمی‌خواند؛ جمع محاسبه‌شده ذخیره شد',
  stock_not_synced: 'موجودی این فاکتور جای دیگری ثبت شده؛ دوباره جابه‌جا نشد', row_rejected_by_database: 'پایگاه داده این ردیف را نپذیرفت',
};

/**
 * Dry run of an import (the wizard's step 2): the real import function inside a savepoint that is rolled back,
 * so every row gets the same checks and the same messages as a real import, and nothing is stored.
 */
export async function previewImport(db: PoolClient, kind: ImportKind, rows: unknown[]): Promise<{ summary: ImportSummary; issues: ImportIssue[] }> {
  await db.query('SAVEPOINT import_preview');
  try {
    const summary = await importBatch(db, kind, `preview-${kind}-${Date.now()}-${Math.random().toString(36).slice(2, 10)}`, rows);
    const issues = await getBatchIssues(db, summary.batch_id, 100);
    return { summary, issues };
  } finally {
    await db.query('ROLLBACK TO SAVEPOINT import_preview');
  }
}

/** Data health: freshness of each input and output, next to data_quality_summary (shown on /import). */
export interface DataFreshness { last_invoice: string | null; last_import: string | null; last_analytics: string | null; last_forecast: string | null; last_model_score: string | null }
export async function getDataFreshness(db: PoolClient): Promise<DataFreshness> {
  return (await db.query(`SELECT
      (SELECT max(purchased_at)::text FROM public.invoices) AS last_invoice,
      (SELECT max(finished_at)::text FROM public.import_batches) AS last_import,
      (SELECT max(computed_at)::text FROM public.customer_metrics_daily) AS last_analytics,
      (SELECT max(created_at)::text FROM public.sales_forecasts) AS last_forecast,
      (SELECT max(created_at)::text FROM public.ml_runs WHERE run_type = 'score') AS last_model_score`)).rows[0];
}
