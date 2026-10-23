// Replenishment reminders (migration 0084): which products repurchase on a cycle, from sales or set by the owner.
// The statistics live in SQL (app.replenishment_cycles); the owner's change goes through set_product_replenish_days.
import type { PoolClient } from 'pg';

export type CycleVerdict = 'regular' | 'irregular' | 'insufficient' | 'owner_set' | 'owner_off';

export interface CycleRow {
  product_id: string; product_name: string; sku: string; is_active: boolean; replenish_days: number | null;
  buyers: number; repeat_buyers: number; intervals: number; median_days: number | null; cv: number | null;
  verdict: CycleVerdict; cycle_days: number | null; source: 'data' | 'owner' | null; due_customers: number;
}

export const VERDICT_FA: Record<CycleVerdict, { text: string; tone: string }> = {
  regular: { text: 'دوره منظم (از داده فروش)', tone: 'success' },
  owner_set: { text: 'دوره تعیین‌شده توسط مالک', tone: 'success' },
  irregular: { text: 'خرید دوباره نامنظم', tone: 'neutral' },
  insufficient: { text: 'داده کافی نیست', tone: 'neutral' },
  owner_off: { text: 'خاموش توسط مالک', tone: 'warning' },
};

export async function getCycles(db: PoolClient, asOf: string): Promise<CycleRow[]> {
  const { rows } = await db.query(`SELECT product_id, product_name, sku, is_active, replenish_days, buyers, repeat_buyers, intervals,
      median_days::float8 AS median_days, cv::float8 AS cv, verdict, cycle_days, source, due_customers
    FROM public.replenishment_report_fast($1::date)`, [asOf]);
  return rows;
}

/** Owner only (checked in SQL, audited): days, 0 = never remind, null = learn from sales. */
export async function setReplenishDays(db: PoolClient, productId: string, days: number | null) {
  await db.query('SELECT public.set_product_replenish_days($1, $2)', [productId, days]);
}
