export function revenuePath(revenue: { actual: number; target: number | null }, elapsed: number, total: number):
  { scheduled: number; shortfall: number; remaining: number; percent: number; dailyFromToday: number } | null;
