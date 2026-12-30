import type { PoolClient } from 'pg';
import { ACC_ERRORS, accountingError } from '@/modules/accounting';

/** Quick sale from the phone (0117): products most sold lately first, so the usual ones are on top. */
export interface SellProduct { id: string; name: string; sale_price: number; sku: string }

export async function listSellProducts(db: PoolClient): Promise<SellProduct[]> {
  return (await db.query(`SELECT p.id, p.name, p.sale_price::float8 AS sale_price, p.sku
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
  if (p.birthday_token) return (await db.query('SELECT public.birthday_sale($1,$2) AS r', [JSON.stringify(p), p.birthday_token])).rows[0].r;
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

/**
 * «تکرار خرید قبلی»: the last valid purchase of the customer with this mobile (this store only, RLS), its lines at
 * today's prices of products still on sale. Nothing for an unknown number (and nothing says whether it is known).
 */
export async function lastPurchase(db: PoolClient, phone: string): Promise<{ product_id: string; qty: number; price: number }[]> {
  return (await db.query(`WITH c AS (SELECT id FROM public.customers WHERE app.normalize_phone(phone) = app.normalize_phone($1) AND erased_at IS NULL LIMIT 1),
      v AS (SELECT i.id FROM public.v_valid_invoices i JOIN c ON c.id = i.customer_id WHERE i.status = 'completed' ORDER BY i.purchased_at DESC LIMIT 1)
    SELECT ii.product_id, sum(ii.quantity)::int AS qty, p.sale_price::float8 AS price
      FROM public.invoice_items ii JOIN v ON v.id = ii.invoice_id JOIN public.products p ON p.id = ii.product_id AND p.is_active
     GROUP BY ii.product_id, p.sale_price`, [phone])).rows;
}

/**
 * What the store gives a customer for their number (loyalty on by default, 0030; the digital receipt when on, 0130),
 * and how many of the last 30 days' valid sales carry a customer.
 */
export interface CounterFacts { loyalty: boolean; toman_per_point: number; point_value_toman: number; max_points_per_invoice: number | null; receipt: boolean; with_phone: number; linked:number; consented:number; total: number }
export async function getCounterFacts(db: PoolClient): Promise<CounterFacts> {
  const r = (await db.query(`SELECT coalesce((SELECT lp.enabled FROM public.loyalty_programs lp), true) AS loyalty,
      coalesce((SELECT lp.toman_per_point FROM public.loyalty_programs lp), 10000)::float8 AS toman_per_point,
      coalesce((SELECT lp.point_value_toman FROM public.loyalty_programs lp), 100)::float8 AS point_value_toman,
      (SELECT (to_jsonb(lp) ->> 'max_points_per_invoice')::integer FROM public.loyalty_programs lp) AS max_points_per_invoice,
      coalesce((SELECT ms.receipt_enabled FROM public.messaging_settings ms), false) AS receipt,
      count(c.id)::int AS linked, count(c.phone_norm)::int AS with_phone,
      count(c.phone_norm) FILTER (WHERE c.consent_sms AND c.marketing_consent)::int AS consented,
      count(*)::int AS total
    FROM public.v_valid_invoices i LEFT JOIN public.customers c ON c.seller_id=i.seller_id AND c.id=i.customer_id AND c.erased_at IS NULL
    WHERE i.status='completed' AND i.purchased_at > now() - interval '30 days' AND i.purchased_at<=now()`)).rows[0];
  return r;
}
