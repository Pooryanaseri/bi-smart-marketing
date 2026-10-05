'use server';

import { createHash } from 'node:crypto';
import { redirect } from 'next/navigation';
import { getSessionClaims } from '@/lib/auth';
import { withTenant } from '@/lib/db';
import { importBatch } from '@/modules/ingestion';
import { csvToImportRows, type ImportKind } from '@/modules/ingestion/csv.mjs';

const KINDS: ImportKind[] = ['customers', 'products', 'invoices'];
const MAX_BYTES = 2 * 1024 * 1024;

/** Owner uploads a CSV. The same file twice is the same batch (GR-04): idempotency key = hash of kind + bytes. */
export async function importCsvAction(formData: FormData) {
  const claims = await getSessionClaims();
  if (!claims || claims.seller_role !== 'owner') throw new Error('فقط مالک فروشگاه می‌تواند داده وارد کند.');
  const kind = String(formData.get('kind') ?? '') as ImportKind;
  const file = formData.get('file');
  if (!KINDS.includes(kind) || !(file instanceof File)) redirect('/import?error=input');
  if (file.size === 0 || file.size > MAX_BYTES) redirect('/import?error=size');
  const bytes = Buffer.from(await file.arrayBuffer());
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
