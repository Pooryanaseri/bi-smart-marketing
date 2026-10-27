import type { PoolClient } from 'pg';
import { isoToJalali } from '@/lib/jalali.mjs';
import { jalaliMonthRange } from '@/modules/acquisition';

/**
 * «هدف امروز» (migration 0133): today's sales target so that this Jalali month's fixed costs are covered, from the
 * margin the store actually keeps; and the day the month turned profitable. The arithmetic is in SQL.
 */
export interface DailyTarget {
  fixed: number | null; basis: 'owner' | 'books' | 'none'; books_monthly: number | null; margin: number | null;
  revenue_90: number; profit_90: number; orders_90: number; month_profit_before_today: number; today_revenue: number; today_profit: number;
  days_left: number; still_needed: number; target_today: number | null; covered_on: string | null; month_start: string;
}

export async function getDailyTarget(db: PoolClient, asOf: string): Promise<DailyTarget> {
  const { jy, jm } = isoToJalali(asOf);
  const { start, end } = jalaliMonthRange(jy, jm);
  const r = (await db.query('SELECT public.daily_target($1::date, $2::date, $3::date) AS r', [start, end, asOf])).rows[0].r;
  const n = (v: unknown) => (v == null ? null : Number(v));
  return {
    ...r, fixed: n(r.fixed), books_monthly: n(r.books_monthly), margin: n(r.margin), revenue_90: Number(r.revenue_90), profit_90: Number(r.profit_90),
    month_profit_before_today: Number(r.month_profit_before_today), today_revenue: Number(r.today_revenue), today_profit: Number(r.today_profit),
    still_needed: Number(r.still_needed), target_today: n(r.target_today), month_start: start,
  };
}

/** Owner: the month's fixed costs (rent, salaries, bills); null goes back to the books' own figure. */
export async function setFixedCosts(db: PoolClient, amount: number | null) {
  await db.query('SELECT public.set_fixed_costs($1)', [amount]);
}
