import type { PoolClient } from 'pg';

/** The products page (0123): the list with stock and recent sales; owner-only create/update. */
export interface ProductRow {
  id: string; sku: string; name: string; category: string | null; sale_price: number; cost_price: number | null; is_active: boolean;
  on_hand: number; sold_30d: number; last_sold_at: string | null; reorder_point: number | null; target_stock: number | null;
}

export async function listProducts(db: PoolClient, q: string | null, includeInactive: boolean): Promise<ProductRow[]> {
  return (await db.query(`SELECT id, sku, name, category, sale_price::float8 AS sale_price, cost_price::float8 AS cost_price, is_active,
      on_hand, sold_30d, last_sold_at, reorder_point, target_stock FROM public.product_list($1, $2)`, [q, includeInactive])).rows;
}
export async function listCategories(db: PoolClient): Promise<string[]> {
  return (await db.query('SELECT name FROM public.product_categories ORDER BY name LIMIT 300')).rows.map((r) => r.name);
}
export async function saveProduct(db: PoolClient, id: string | null, p: Record<string, unknown>): Promise<string> {
  return (await db.query('SELECT public.product_save($1, $2) AS id', [id, JSON.stringify(p)])).rows[0].id;
}

/** New arrivals for VIP customers first (0124): the products of the last 30 days, and the VIPs who can get an SMS. */
export interface ArrivalsPreview { products: { id: string; name: string; created_at: string; on_hand: number }[]; vip: number; vip_reachable: number }
export async function newArrivalsPreview(db: PoolClient): Promise<ArrivalsPreview> {
  return (await db.query('SELECT public.new_arrivals_preview() AS p')).rows[0].p;
}
export async function newArrivalsCampaign(db: PoolClient, productIds: string[], message: string) {
  return (await db.query('SELECT public.new_arrivals_campaign($1, $2) AS r', [productIds, message])).rows[0].r as
    { campaign_id: string; accepted?: boolean; reason?: string; status: string; duplicate?: boolean };
}

/** A discount for every VIP customer (0125): set and approved by the owner, given at the till whether or not the
 *  customer accepted SMS; offered only when the whole offer's expected incremental net profit is positive (GR-06). */
export interface VipOfferQuote {
  messaged_customers: number; unmessaged_customers: number; discount_pct: number; message_cost: number;
  delta_messaged: number; delta_unmessaged: number; expected_delta_net_profit: number; break_even_pct: number | null;
  uplift: { used_uplift_pp: number; source: string };
}
export interface VipOfferRow {
  campaign_id: string; name: string; status: string; pct: number; starts_at: string | null; ends_at: string | null;
  offered: number; control: number; redemptions: number; discount_given: number; np_per_offered: number | null; np_per_control: number | null;
  quote: VipOfferQuote | null;
}
export async function vipOfferCreate(db: PoolClient, pct: number, productIds: string[], days: number, message: string) {
  return (await db.query('SELECT public.vip_offer_create($1, $2, $3, $4) AS r', [pct, productIds.length ? productIds : null, days, message])).rows[0].r as
    { campaign_id: string; accepted?: boolean; reason?: string; status?: string; duplicate?: boolean; quote: VipOfferQuote };
}
export async function vipOfferResults(db: PoolClient): Promise<VipOfferRow[]> {
  return (await db.query(`SELECT campaign_id, name, status, pct::float8 AS pct, starts_at, ends_at, offered, control, redemptions,
      discount_given::float8 AS discount_given, np_per_offered::float8 AS np_per_offered, np_per_control::float8 AS np_per_control, quote
    FROM public.vip_offer_results()`)).rows;
}
export async function customerVipOffers(db: PoolClient, customerId: string) {
  return (await db.query('SELECT campaign_id, pct::float8 AS pct, ends_at, products FROM public.customer_vip_offers($1)', [customerId])).rows as
    { campaign_id: string; pct: number; ends_at: string; products: string[] | null }[];
}
