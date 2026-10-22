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
    FROM public.product_discount_response($1::date)`, [asOf])).rows;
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
