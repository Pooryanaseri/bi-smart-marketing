// KPI / Profitability Analytics — public contract (GR-02; PDF §8, §16, §18).
// Numbers come from SQL (sales_summary, my_benchmark); this module only maps them.
import type { PoolClient } from 'pg';
import type { WeekDrivers } from '@/lib/whyweek.mjs';

export async function weekDrivers(db: PoolClient, asOf: string): Promise<WeekDrivers> {
  return (await db.query('SELECT public.week_drivers($1::date) AS data',[asOf])).rows[0].data;
}

export interface PeriodStats {
  revenue: number; net_profit: number; orders: number; discount_cost: number; margin: number | null; aov: number | null;
  customers: number; new_customers: number; returning_customers: number; returning_share: number | null;
  returned_orders: number; return_rate: number | null;
}
export interface DailyPoint { day: string; revenue: number; net_profit: number; orders: number }
export interface SalesSummary {
  as_of: string; days: number; current: PeriodStats; previous: PeriodStats;
  repeat_purchase_rate: number | null; buyers_lifetime: number;
  daily: DailyPoint[]; top_categories: { category: string; revenue: number; net_profit: number }[] | null;
  definitions: Record<string, string>;
}
export interface BenchmarkGroup {
  grouping: 'industry' | 'industry_city' | 'industry_region' | 'all'; industry: string; city: string | null; region: string | null;
  sellers: number; average_daily_sales: number; average_weekly_sales: number; average_invoice_count: number;
  average_order_value: number | null; top_category: string | null; repeat_rate: number | null; discount_share: number | null;
  period_start: string; period_end: string;
}
/** migration 0105: the store's own figures always; groups of 5+ stores only (privacy floor); 'all' while the trade is thin */
export interface Benchmark {
  available: boolean; reason: 'industry_not_set' | 'not_enough_sellers' | null; industry: string | null; min_sellers: number;
  groups: BenchmarkGroup[];
  mine: { daily_sales: number; weekly_sales: number; invoices: number; average_order_value: number | null; repeat_rate: number | null; discount_share: number | null };
}

const numify = <T extends object>(o: T): T =>
  Object.fromEntries(Object.entries(o).map(([k, v]) => [k, typeof v === 'string' && /^-?\d+(\.\d+)?$/.test(v) ? Number(v) : v])) as T;

/** Figures used by the home weekly narrative. Only look up purchase history for this fortnight's buyers. */
export async function getWeeklySalesComparison(db: PoolClient, asOf: string) {
  type Figures = Pick<PeriodStats, 'revenue' | 'orders' | 'net_profit' | 'discount_cost' | 'customers' | 'new_customers' | 'aov'>;
  const { rows } = await db.query<Figures>(`
    WITH recent AS MATERIALIZED (
      SELECT customer_id, total_amount, net_profit, discount_amount, purchased_at >= app.day_start($1::date - 7) AS current_week
      FROM public.v_valid_invoices WHERE status = 'completed'
        AND purchased_at >= app.day_start($1::date - 14) AND purchased_at < app.day_start($1::date)
    ), buyers AS (
      SELECT DISTINCT current_week, customer_id FROM recent WHERE customer_id IS NOT NULL
    ), counts AS (
      SELECT b.current_week, count(*)::int AS customers, count(*) FILTER (WHERE NOT EXISTS (
        SELECT 1 FROM public.v_valid_invoices old WHERE old.status = 'completed' AND old.customer_id = b.customer_id
          AND old.purchased_at < app.day_start($1::date - CASE WHEN b.current_week THEN 7 ELSE 14 END)
      ))::int AS new_customers FROM buyers b GROUP BY b.current_week
    )
    SELECT coalesce(sum(r.total_amount),0)::float8 AS revenue, coalesce(sum(r.net_profit),0)::float8 AS net_profit,
      coalesce(sum(r.discount_amount),0)::float8 AS discount_cost, count(r.current_week)::int AS orders,
      round(sum(r.total_amount) / nullif(count(r.current_week),0))::float8 AS aov,
      coalesce(c.customers,0) AS customers, coalesce(c.new_customers,0) AS new_customers
    FROM (VALUES (true),(false)) w(current_week)
    LEFT JOIN recent r USING (current_week) LEFT JOIN counts c USING (current_week)
    GROUP BY w.current_week, c.customers, c.new_customers ORDER BY w.current_week DESC`, [asOf]);
  return { current: rows[0], previous: rows[1] };
}

export async function getSalesSummary(db: PoolClient, asOf: string, days = 30): Promise<SalesSummary> {
  const { rows } = await db.query('SELECT public.sales_summary($1::date, $2) AS s', [asOf, days]);
  const s = rows[0].s;
  return {
    ...s,
    definitions: { ...s.definitions, net_profit: "Completed invoice item revenue less item discounts, product costs, invoice discounts and wallet credit spent." },
    current: numify(s.current), previous: numify(s.previous),
    repeat_purchase_rate: s.repeat_purchase_rate === null ? null : Number(s.repeat_purchase_rate),
    daily: (s.daily ?? []).map((d: DailyPoint) => ({ day: d.day, revenue: Number(d.revenue), net_profit: Number(d.net_profit), orders: Number(d.orders) })),
    top_categories: (s.top_categories ?? []).map((c: { category: string; revenue: string; net_profit: string }) =>
      ({ category: c.category, revenue: Number(c.revenue), net_profit: Number(c.net_profit) })),
  };
}

export async function getBenchmark(db: PoolClient, asOf: string): Promise<Benchmark> {
  const { rows } = await db.query('SELECT public.my_benchmark($1::date) AS b', [asOf]);
  return rows[0].b;
}

/** Relative change vs the previous period; null when there is no base. */
export function change(cur: number | null, prev: number | null): number | null {
  if (cur === null || prev === null || prev === 0) return null;
  return (cur - prev) / Math.abs(prev);
}

export const GROUPING_LABEL: Record<BenchmarkGroup['grouping'], string> = {
  industry: 'هم‌صنف‌ها در کل کشور', industry_city: 'هم‌صنف‌های هم‌شهر', industry_region: 'هم‌صنف‌های هم‌استان', all: 'همه فروشگاه‌های پلتفرم',
};
