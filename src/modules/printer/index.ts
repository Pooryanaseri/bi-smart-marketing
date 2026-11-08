import { createHash, randomBytes } from 'node:crypto';
import type { PoolClient } from 'pg';
import { parseReceiptBest, type ReceiptDraft } from '@/lib/receipt-text.mjs';
import { listSellProducts, quickSale, quickSaleError, type SellProduct } from '@/modules/quick-sale';

/**
 * «چاپگر مجازی» (0164): the receipts a shop computer's agent sent, read against the store's products, recorded by a
 * person with one tap as the ordinary quick sale (key printer:<receipt>, so a second tap records nothing), or set aside.
 */
export interface PrinterAgent { id: string; name: string; created_at: string; last_seen_at: string | null; revoked_at: string | null }
export interface PrintedReceipt { id: string; body: string; image_only: boolean; printed_at: string; agent: string; draft: (ReceiptDraft & { visual: boolean }) | null }

/** Owner: a new agent; its token is returned this once and only its SHA-256 is kept. */
export async function createPrinterAgent(db: PoolClient, name: string): Promise<{ id: string; token: string }> {
  const token = randomBytes(24).toString('base64url');
  const hash = createHash('sha256').update(token).digest('hex');
  const r = await db.query<{ id: string }>('INSERT INTO public.printer_agents (seller_id, name, token_hash) VALUES (app.current_seller_id(), $1, $2) RETURNING id',
    [name.trim().slice(0, 60) || 'کامپیوتر فروشگاه', hash]);
  return { id: r.rows[0].id, token };
}

export async function listPrinterAgents(db: PoolClient): Promise<PrinterAgent[]> {
  return (await db.query('SELECT id, name, created_at::text, last_seen_at::text, revoked_at::text FROM public.printer_agents ORDER BY created_at DESC')).rows;
}

export async function revokePrinterAgent(db: PoolClient, id: string) {
  const r = await db.query('UPDATE public.printer_agents SET revoked_at = now() WHERE id = $1 AND revoked_at IS NULL', [id]);
  if (!r.rowCount) throw new Error('این اتصال پیدا نشد یا قبلاً قطع شده است.');
}

/** The receipts waiting for a person (newest first), each read against today's products. */
export async function listPendingReceipts(db: PoolClient, limit = 50): Promise<{ receipts: PrintedReceipt[]; pending: number }> {
  const products = await listSellProducts(db);
  // the computer's name only for the owner (agents are the owner's to see, RLS); staff see the receipts all the same
  const rows = (await db.query(`SELECT r.id, r.body, r.image_only, r.printed_at::text, coalesce(a.name, '') AS agent FROM public.printed_receipts r
      LEFT JOIN public.printer_agents a ON a.id = r.agent_id WHERE r.status = 'pending' ORDER BY r.printed_at DESC LIMIT $1`, [limit])).rows;
  const pending = Number((await db.query("SELECT count(*) AS n FROM public.printed_receipts WHERE status = 'pending'")).rows[0].n);
  return { receipts: rows.map((r) => ({ ...r, draft: r.image_only ? null : parseReceiptBest(r.body, products) })), pending };
}

async function recordOne(db: PoolClient, id: string, userId: string, products: SellProduct[], onlyMatching: boolean): Promise<string | null> {
  const r = (await db.query<{ body: string; image_only: boolean }>(
    "SELECT body, image_only FROM public.printed_receipts WHERE id = $1 AND status = 'pending' FOR UPDATE", [id])).rows[0];
  if (!r) throw new Error('این رسید دیگر منتظر نیست.');
  if (r.image_only) throw new Error('این رسید تصویری است و متنی برای ثبت ندارد.');
  const d = parseReceiptBest(r.body, products);
  if (!d.items.length) throw new Error('در این رسید کالایی از فهرست کالاها پیدا نشد.');
  if (onlyMatching && !d.matches) return null;
  const sale = await quickSale(db, {
    idempotency_key: `printer:${id}`, phone: d.phone ?? '', name: '', channel: '', pay: d.pay ?? 'cash', consent_sms: false,
    discount_amount: Math.max(0, Math.round(d.discount)), note: 'از چاپگر',
    items: d.items.map((i) => ({ product_id: i.product_id, quantity: i.qty, unit_price: i.price })),
  }).catch((e) => { throw quickSaleError(e); });
  await db.query(`UPDATE public.printed_receipts SET status = 'recorded', invoice_id = $2, decided_by = $3, decided_at = now() WHERE id = $1`,
    [id, sale.invoice_id, userId]);
  return sale.order_number;
}

/** One receipt into a sale (owner or staff); the receipt's own prices, discount, payment and customer number. */
export async function recordReceipt(db: PoolClient, id: string, userId: string): Promise<string> {
  return (await recordOne(db, id, userId, await listSellProducts(db), false))!;
}

/** Every pending receipt whose lines add up to its own total; each on its own (one failing does not stop the rest). */
export async function recordMatchingReceipts(db: PoolClient, userId: string): Promise<{ recorded: number; failed: number }> {
  const products = await listSellProducts(db);
  const ids = (await db.query<{ id: string }>("SELECT id FROM public.printed_receipts WHERE status = 'pending' AND NOT image_only ORDER BY printed_at")).rows;
  let recorded = 0, failed = 0;
  for (const { id } of ids) {
    await db.query('SAVEPOINT one');
    try { if (await recordOne(db, id, userId, products, true)) recorded++; await db.query('RELEASE SAVEPOINT one'); }
    catch { failed++; await db.query('ROLLBACK TO SAVEPOINT one'); }
  }
  return { recorded, failed };
}

export async function ignoreReceipt(db: PoolClient, id: string, userId: string) {
  const r = await db.query(`UPDATE public.printed_receipts SET status = 'ignored', decided_by = $2, decided_at = now() WHERE id = $1 AND status = 'pending'`, [id, userId]);
  if (!r.rowCount) throw new Error('این رسید دیگر منتظر نیست.');
}
