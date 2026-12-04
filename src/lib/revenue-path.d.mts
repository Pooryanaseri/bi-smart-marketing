export function weekdaySchedule(days: number[]): number[] | null;
export function revenuePath(revenue: { weights?: number[] | null; actual: number; target: number | null }, elapsed: number, total: number):
  { scheduled: number; shortfall: number; remaining: number; percent: number; dailyFromToday: number } | null;
export function revenueScenarios(revenue: { actual: number; target: number | null; recent_week: number | null; preceding_week: number | null }, elapsed: number, total: number):
  { recent: { end: number; gap: number }; preceding: { end: number; gap: number } } | null;
