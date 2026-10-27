import type { PoolClient } from 'pg';
import { ACC_ERRORS, accountingError } from '@/modules/accounting';

/** Quick sale from the phone (0117): products most sold lately first, so the usual ones are on top. */
export interface SellProduct { id: string; name: string; sale_price: number }

export async function listSellProducts(db: PoolClient): Promise<SellProduct[]> {
  return (await db.query(`SELECT p.id, p.name, p.sale_price::float8 AS sale_price
    FROM public.products p
    LEFT JOIN (SELECT ii.product_id, count(*) AS n FROM public.invoice_items ii JOIN public.v_valid_invoices v ON v.id = ii.invoice_id
               WHERE v.purchased_at > now() - interval '60 days' GROUP BY 1) s ON s.product_id = p.id
    WHERE p.is_active ORDER BY coalesce(s.n, 0) DESC, p.name LIMIT 500`)).rows;
}

/**
 * «سؤال طلایی صندوق» (0132): for each product, the item its buyers most often also take (best expected profit),
 * from the latest basket analysis; and which of the shown ones the sale took (read from the invoice).
 */
export interface TillAddon { antecedent_id: string; product_id: string; name: string; price: number; confidence: number; sample_size: number; unit_profit: number }
export async function listTillAddons(db: PoolClient): Promise<TillAddon[]> {
  return (await db.query('SELECT * FROM public.till_addon_rules()')).rows.map((r) => ({
    ...r, price: Number(r.price), confidence: Number(r.confidence), unit_profit: Number(r.unit_profit) }));
}
export async function recordTillAddons(db: PoolClient, invoiceId: string, shown: { antecedent: string; product: string }[]) {
  await db.query('SELECT public.record_till_addons($1, $2)', [invoiceId, JSON.stringify(shown.slice(0, 20))]);
}
export async function tillAddonResults(db: PoolClient): Promise<{ shown: number; accepted: number; net_profit: number }> {
  const r = (await db.query('SELECT public.till_addon_results(30) AS r')).rows[0].r;
  return { shown: r.shown, accepted: r.accepted, net_profit: Number(r.net_profit) };
}

export interface QuickSaleResult { invoice_id: string; order_number: string; total: number; due: number; customer_id: string | null; new_customer: boolean; consent_needs_owner: boolean; reused: boolean; vip_discount: number }

export async function quickSale(db: PoolClient, p: Record<string, unknown>): Promise<QuickSaleResult> {
  return (await db.query('SELECT public.quick_sale($1) AS r', [JSON.stringify(p)])).rows[0].r;
}

export async function quickProduct(db: PoolClient, name: string, sale: number, cost: number, stock: number | null, key: string): Promise<string> {
  return (await db.query('SELECT public.quick_product($1, $2, $3, $4, $5) AS id', [name, sale, cost, stock, key])).rows[0].id;
}

/** The accounting sale's English refusals in Persian (our own Persian RAISEs pass through as they are). */
export function quickSaleError(e: unknown): Error {
  const err = e as { routine?: string; message?: string };
  if (err.routine === 'exec_stmt_raise' && /[؀-ۿ]/.test(err.message ?? '')) return new Error(err.message);
  const key = accountingError(e);
  return new Error(key === 'failed' ? 'فروش ثبت نشد. دوباره تلاش کنید.' : ACC_ERRORS[key]);
}
