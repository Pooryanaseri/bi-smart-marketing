export function realGrowth(rows: { period: number; revenue: number; real_revenue: number; price_change: number | null; to_today: number }[]):
  { now: number; then: number; thenReal: number; nominal: number; real: number; priceRise: number | null; measuredPeriods: number } | null;
