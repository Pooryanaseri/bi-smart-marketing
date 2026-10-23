// Discount depth per product and staged markdown for dead stock (migration 0080). The arithmetic lives in SQL.
import type { PoolClient } from 'pg';

export interface DepthRow { depth_pct: number; units_per_week: number; delta_net_profit_per_week: number }
export interface DiscountResponse {
  product_id: string; sku: string; product_name: string; weeks: number; discounted_weeks: number; avg_discount_pct: number | null;
  slope: number | null; slope_lo: number | null; source: 'product' | 'category' | 'none'; base_weekly_units: number;
  price: number; cost: number; recommended_depth_pct: number | null; delta_np_per_week: number | null;
  verdict: 'discount_pays' | 'no_profitable_discount' | 'unknown'; evidence: { depths: DepthRow[]; max_discount_pct: number };
}

export async function getDiscountResponse(db: PoolClient, asOf: string): Promise<DiscountResponse[]> {
  return (await db.query(`SELECT product_id, sku, product_name, weeks, discounted_weeks, avg_discount_pct::float8 AS avg_discount_pct,
      slope::float8 AS slope, slope_lo::float8 AS slope_lo, source, base_weekly_units::float8 AS base_weekly_units, price::float8 AS price,
      cost::float8 AS cost, recommended_depth_pct::float8 AS recommended_depth_pct, delta_np_per_week::float8 AS delta_np_per_week, verdict, evidence
    FROM public.product_discount_response_fast($1::date)`, [asOf])).rows;
}

export interface MarkdownStage { stage: number; depth_pct: number; days: number; expected_units: number; delta_net_profit: number }
export interface MarkdownPlan {
  product_id: string; sku: string; product_name: string; on_hand: number; price: number; cost: number; source: 'product' | 'category' | 'none';
  stages: MarkdownStage[]; expected_units: number; expected_delta_np: number; verdict: 'plan' | 'no_profitable_markdown' | 'unknown_response';
  evidence: { holding_cost_pct_month: number | null; velocity_per_day: number };
}

export async function getMarkdownPlans(db: PoolClient, asOf: string): Promise<MarkdownPlan[]> {
  return (await db.query(`SELECT product_id, sku, product_name, on_hand::float8 AS on_hand, price::float8 AS price, cost::float8 AS cost, source,
      stages, expected_units::float8 AS expected_units, expected_delta_np::float8 AS expected_delta_np, verdict, evidence
    FROM public.markdown_plan($1::date)`, [asOf])).rows;
}

export const SOURCE_FA = { product: 'رفتار خود کالا', category: 'رفتار دسته‌بندی', none: 'داده کافی نیست' } as const;

/** Free-shipping threshold candidates (migration 0089): what each costs and the share of near orders that must top up. */
export interface FreeShippingRow {
  threshold: number; orders: number; orders_above: number; fees_lost: number; orders_near: number; avg_gap: number | null;
  gain_if_all: number; breakeven_share: number | null; delta_at_25: number; delta_at_50: number; margin: number;
  orders_paying_fee: number; verdict: 'plausible' | 'needs_many_to_top_up' | 'never_pays' | 'already_free';
}

export async function getFreeShipping(db: PoolClient, asOf: string, days = 180): Promise<FreeShippingRow[]> {
  return (await db.query(`SELECT threshold::float8 AS threshold, orders, orders_above, fees_lost::float8 AS fees_lost, orders_near,
      avg_gap::float8 AS avg_gap, gain_if_all::float8 AS gain_if_all, breakeven_share::float8 AS breakeven_share,
      delta_at_25::float8 AS delta_at_25, delta_at_50::float8 AS delta_at_50, margin::float8 AS margin, orders_paying_fee, verdict
    FROM public.free_shipping_analysis($1::date, $2)`, [asOf, days])).rows;
}

/** Products whose purchase cost today is above the books' average cost (migration 0098). */
export interface LaggingPrice {
  product_id: string; sku: string; product_name: string; sale_price: number; cost_price: number; replacement_cost: number;
  replacement_cost_at: string | null; margin_now: number | null; margin_at_replacement: number | null; price_to_keep_margin: number | null; below_cost: boolean;
}

export async function getLaggingPrices(db: PoolClient): Promise<LaggingPrice[]> {
  return (await db.query(`SELECT product_id, sku, product_name, sale_price::float8 AS sale_price, cost_price::float8 AS cost_price,
      replacement_cost::float8 AS replacement_cost, replacement_cost_at::text, margin_now::float8 AS margin_now,
      margin_at_replacement::float8 AS margin_at_replacement, price_to_keep_margin::float8 AS price_to_keep_margin, below_cost
    FROM public.lagging_prices()`)).rows;
}

/** Owner: what one unit costs to buy today; null clears it (the function checks the role). */
export async function setReplacementCost(db: PoolClient, productId: string, cost: number | null) {
  await db.query('SELECT public.set_replacement_cost($1, $2)', [productId, cost]);
}

export async function productIdBySku(db: PoolClient, sku: string): Promise<string | null> {
  return (await db.query('SELECT id FROM public.products WHERE sku = $1', [sku])).rows[0]?.id ?? null;
}
