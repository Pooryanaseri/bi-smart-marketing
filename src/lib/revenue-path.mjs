// The SQL goal period includes the analysis date in elapsed days. Treat the
// reference as the end-of-day schedule, even when today's sales are incomplete.
export function revenuePath({ actual, target }, elapsed, total) {
  if (!Number.isFinite(actual) || !Number.isFinite(target) || target <= 0 ||
      !Number.isInteger(total) || !Number.isInteger(elapsed) || elapsed < 1 || elapsed > total) return null;
  const scheduled = Math.round(target * elapsed / total);
  const remaining = Math.max(0, target - actual);
  return { scheduled, shortfall: Math.max(0, scheduled - actual), remaining,
    percent: actual * 100 / target, dailyFromToday: Math.ceil(remaining / (total - elapsed + 1)) };
}
