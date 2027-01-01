// Real growth (migration 0097): pure, so it is unit-tested.

/**
 * The last 90 days against the same 90 days a year earlier (periods 0-2 vs 12-14), in toman and in today's toman,
 * and how much the store's prices rose over the year. null when a year of sales is not there yet.
 * @param {{ period: number, revenue: number, real_revenue: number, price_change: number | null, to_today: number }[]} rows
 */
export function realGrowth(rows) {
  const sum = (from, to, k) => rows.filter((r) => r.period >= from && r.period <= to).reduce((t, r) => t + r[k], 0);
  const now = sum(0, 2, 'revenue'), then = sum(12, 14, 'revenue'), thenReal = sum(12, 14, 'real_revenue');
  const yearAgo = rows.find((r) => r.period === 12);
  const measuredPeriods = rows.filter((r) => r.period >= 1 && r.period <= 12 && r.price_change != null).length;
  if (!then || !thenReal || measuredPeriods!==12 || rows.some(r=>r.period<=14 && r.revenue>0 && r.real_revenue==null)) return null;
  return { now, then, thenReal, nominal: now / then - 1, real: now / thenReal - 1, priceRise: yearAgo ? yearAgo.to_today - 1 : null, measuredPeriods };
}
