// «ساعت‌های شلوغ» (migration 0151): the day × hour grid of net profit per week and what it says, in plain numbers.

export const DAYS_FA = ['شنبه', 'یکشنبه', 'دوشنبه', 'سه‌شنبه', 'چهارشنبه', 'پنجشنبه', 'جمعه'];

/**
 * data: sales_heatmap's jsonb. Returns the open hours (first to last hour with a sale), a 7 × hours grid of
 * per-week figures, the level 0–4 of each cell (share of the busiest cell, for the colour), the three best
 * slots, the three quietest slots inside the hours the store sells, and the share of profit in the top fifth.
 */
export function heatmap(data) {
  const weeks = Math.max(Number(data.weeks) || 1, 1);
  const cells = (data.cells ?? []).map((c) => ({ day: c.day, hour: c.hour, invoices: Number(c.invoices) / weeks,
    revenue: Number(c.revenue) / weeks, profit: Number(c.net_profit) / weeks }));
  if (cells.length === 0) return { hours: [], grid: [], best: [], quiet: [], topShare: null, weeks, total: 0 };
  const hs = cells.map((c) => c.hour);
  const hours = Array.from({ length: Math.max(...hs) - Math.min(...hs) + 1 }, (_, k) => Math.min(...hs) + k);
  const at = new Map(cells.map((c) => [`${c.day}:${c.hour}`, c]));
  const max = Math.max(...cells.map((c) => c.profit), 0);
  const grid = DAYS_FA.map((_, day) => hours.map((hour) => {
    const c = at.get(`${day}:${hour}`) ?? { day, hour, invoices: 0, revenue: 0, profit: 0 };
    return { ...c, level: max > 0 && c.profit > 0 ? Math.min(4, Math.ceil((c.profit / max) * 4)) : 0 };
  }));
  const all = grid.flat();
  const total = all.reduce((s, c) => s + Math.max(c.profit, 0), 0);
  const byProfit = [...all].sort((a, b) => b.profit - a.profit || a.day - b.day || a.hour - b.hour);
  // quiet: days the store sells on at all, inside its hours, fewest receipts first
  const openDays = new Set(cells.map((c) => c.day));
  const quiet = all.filter((c) => openDays.has(c.day)).sort((a, b) => a.invoices - b.invoices || a.day - b.day || a.hour - b.hour).slice(0, 3);
  const top = byProfit.slice(0, Math.max(1, Math.round(all.length / 5)));
  return { hours, grid, best: byProfit.filter(c => c.profit > 0).slice(0, 3), quiet, weeks, total,
    topShare: total > 0 ? top.reduce((s, c) => s + Math.max(c.profit, 0), 0) / total : null };
}
