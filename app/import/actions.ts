'use server';

import { createHash } from 'node:crypto';
import { redirect } from 'next/navigation';
import { flashMessage, guarded } from '@/lib/flash';
import { canPrepare, getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { importBatch, previewImport, type ImportIssue, type ImportSummary } from '@/modules/ingestion';
import { columnMapping, csvToImportRows, type ImportKind } from '@/modules/ingestion/csv.mjs';

const KINDS: ImportKind[] = ['customers', 'products', 'invoices'];
const MAX_BYTES = 2 * 1024 * 1024;

/** Owner uploads a CSV. The same file twice is the same batch (GR-04): idempotency key = hash of kind + bytes. */
async function importCsvAction_(formData: FormData) {
  const claims = await getSessionClaims('/import');
  if (!claims || !canPrepare(claims)) throw new Error('فقط مالک فروشگاه می‌تواند داده وارد کند.');
  const kind = String(formData.get('kind') ?? '') as ImportKind;
  const file = formData.get('file');
  const text = formData.get('csvText');      // the wizard's confirm step sends the previewed text back
  if (!KINDS.includes(kind) || (!(file instanceof File && file.size > 0) && typeof text !== 'string')) redirect('/import?error=input');
  const bytes = file instanceof File && file.size > 0 ? Buffer.from(await file.arrayBuffer()) : Buffer.from(String(text), 'utf8');
  if (bytes.length === 0 || bytes.length > MAX_BYTES) redirect('/import?error=size');
  let rows: unknown[];
  try {
    rows = csvToImportRows(kind, bytes.toString('utf8')).rows;
  } catch {
    redirect('/import?error=parse');
  }
  if (rows.length === 0) redirect('/import?error=empty');
  const key = `csv-${kind}-${createHash('sha256').update(kind).update(bytes).digest('hex').slice(0, 40)}`;
  const summary = await withTenant(claims, (db) => importBatch(db, kind, key, rows));
  redirect(`/import?batch=${summary.batch_id}${summary.reused ? '&reused=1' : ''}`);
}

/** The wizard's step 2: everything the real import would do and say, nothing stored. */
export interface PreviewState {
  error?: string;
  kind?: ImportKind; fileName?: string; csvText?: string;
  mapping?: { header: string; field: string | null }[];
  sample?: Record<string, unknown>[];
  summary?: ImportSummary; issues?: ImportIssue[];
}

export async function previewCsvAction(_prev: PreviewState | null, formData: FormData): Promise<PreviewState> {
  const claims = await getSessionClaims('/import');
  if (!claims || !canPrepare(claims)) return { error: 'فقط مالک فروشگاه می‌تواند داده وارد کند.' };
  const kind = String(formData.get('kind') ?? '') as ImportKind;
  const file = formData.get('file');
  if (!KINDS.includes(kind) || !(file instanceof File)) return { error: 'نوع داده و فایل را انتخاب کنید.' };
  if (file.size === 0 || file.size > MAX_BYTES) return { error: 'فایل خالی است یا از ۲ مگابایت بزرگ‌تر است.' };
  const csvText = Buffer.from(await file.arrayBuffer()).toString('utf8');
  let rows: Record<string, unknown>[];
  try {
    rows = csvToImportRows(kind, csvText).rows;
  } catch {
    return { error: 'فایل CSV خوانا نیست (مثلاً یک گیومه باز مانده) یا بیش از ۵۰۰۰ ردیف دارد.' };
  }
  if (rows.length === 0) return { error: 'فایل ردیف داده‌ای ندارد.' };
  let preview: Awaited<ReturnType<typeof previewImport>>;
  try {
    preview = await withTenant(claims, (db) => previewImport(db, kind, rows));
  } catch (e) {
    return { error: flashMessage(e) };                       // the wizard shows it in place
  }
  const { summary, issues } = preview;
  return { kind, fileName: file.name, csvText, mapping: columnMapping(kind, csvText), sample: rows.slice(0, 5), summary, issues };
}

// ---- what the forms call: a failure becomes a notice on the same page, never the error screen (src/lib/flash.ts)
export async function importCsvAction(formData: FormData) { return guarded(() => importCsvAction_(formData)); }
