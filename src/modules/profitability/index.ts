// KPI / Profitability Analytics — public contract (GR-02; PDF §8, §16, §18).
// Numbers come from SQL (sales_summary, my_benchmark); this module only maps them.
import type { PoolClient } from 'pg';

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
