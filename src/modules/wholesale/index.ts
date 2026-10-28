import type { PoolClient } from 'pg';

/**
 * «قیمت عمده» (migration 0149): fixed volume tiers for wholesale buyers, never under the store's floor margin over the
 * decision cost; the price list per tier, a pro-forma by the order's total units, and what wholesale buyers bought and
 * were given by hand in 180 days.
 */
export interface Tier { min_units: number; discount_pct: number }
export interface Settings { min_margin_pct: number; tiers: Tier[] }
export interface PriceRow {
  product_id: string; name: string; sku: string; sale_price: number; cost: number; tier: number; min_units: number; discount_pct: number;
  price: number; unit_profit: number; margin_pct: number | null; floored: boolean;
}
export interface QuoteLine { product_id: string; name: string; sku: string; qty: number; retail: number; price: number; amount: number; profit: number; floored: boolean; below_cost: boolean }
export interface Quote {
  units: number; tier: number | null; min_units: number | null; discount_pct: number | null; min_margin_pct: number;
  next: { min_units: number; discount_pct: number; more_units: number } | null;
  lines: QuoteLine[]; retail_total: number; total: number; profit: number; missing: number;
}
export interface Evidence {
  wholesalers: number; buyers: number; orders: number; median_units: number | null; revenue: number; net_profit: number;
  hand_discount: number; hand_discount_share: number | null; rule: string;
}

/** A starting point before the owner sets tiers: the first tier near what wholesale buyers already take per order. */
export function suggestedTiers(medianUnits: number | null): Tier[] {
  const first = Math.max(6, Math.round(medianUnits ?? 6));
  return [{ min_units: first, discount_pct: 5 }, { min_units: first * 2, discount_pct: 8 }, { min_units: first * 4, discount_pct: 12 }];
}

export async function getWholesale(db: PoolClient, asOf: string) {
  const s = (await db.query('SELECT min_margin_pct, tiers FROM public.wholesale_settings')).rows[0];
  const settings: Settings | null = s ? { min_margin_pct: Number(s.min_margin_pct), tiers: s.tiers } : null;
  const list: PriceRow[] = settings ? (await db.query('SELECT * FROM public.wholesale_price_list()')).rows.map((r) => ({
    ...r, sale_price: Number(r.sale_price), cost: Number(r.cost), discount_pct: Number(r.discount_pct), price: Number(r.price),
    unit_profit: Number(r.unit_profit), margin_pct: r.margin_pct == null ? null : Number(r.margin_pct) })) : [];
  const e = (await db.query('SELECT public.wholesale_evidence($1::date) AS e', [asOf])).rows[0].e;
  const evidence: Evidence = { ...e, median_units: e.median_units == null ? null : Number(e.median_units), revenue: Number(e.revenue),
    net_profit: Number(e.net_profit), hand_discount: Number(e.hand_discount), hand_discount_share: e.hand_discount_share == null ? null : Number(e.hand_discount_share) };
  const store: string = (await db.query('SELECT name FROM public.sellers LIMIT 1')).rows[0]?.name ?? '';
  return { settings, list, evidence, store };
}

export async function getQuote(db: PoolClient, lines: { product_id: string; qty: number }[]): Promise<Quote> {
  const q = (await db.query('SELECT public.wholesale_quote($1::jsonb) AS q', [JSON.stringify(lines)])).rows[0].q;
  const n = (v: unknown) => (v == null ? null : Number(v));
  return { ...q, discount_pct: n(q.discount_pct), min_margin_pct: Number(q.min_margin_pct), retail_total: Number(q.retail_total), total: Number(q.total), profit: Number(q.profit),
    lines: q.lines.map((l: QuoteLine) => ({ ...l, retail: Number(l.retail), price: Number(l.price), amount: Number(l.amount), profit: Number(l.profit) })) };
}

/** Owner only (the function refuses anyone else); the database checks the tiers rise. */
export async function setWholesaleSettings(db: PoolClient, v: Settings) {
  await db.query('SELECT public.set_wholesale_settings($1, $2::jsonb)', [v.min_margin_pct, JSON.stringify(v.tiers)]);
}
