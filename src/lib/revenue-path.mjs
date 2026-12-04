// The SQL goal period includes the analysis date in elapsed days. Treat the
// reference as the end-of-day schedule, even when today's sales are incomplete.
// Days are aligned to the first weekday of the goal period (84 is a whole
// number of weeks). Check the weekday shape on four later, untouched weeks.
export function weekdaySchedule(days) {
  if (days.length !== 84 || days.some(v => !Number.isFinite(v) || v < 0)) return null;
  const weights = Array(7).fill(0);
  let uniformError=0, weeklyError=0;
  for (let start=0; start<84; start+=7) {
    const week=days.slice(start,start+7), sum=week.reduce((a,b)=>a+b,0);
    if (sum<=0) return null;
    week.forEach((v,d)=>{
      if (start<56) weights[d] += v/sum/8;
      else {
        uniformError += Math.abs(v/sum-1/7);
        weeklyError += Math.abs(v/sum-weights[d]);
      }
    });
  }
  return weeklyError+1e-8 < 0.9*uniformError ? weights : null;
}

function scheduleWeight(weights,n) {
  return Math.floor(n/7) + weights.slice(0,n%7).reduce((a,b)=>a+b,0);
}

export function revenuePath({ actual, target, weights }, elapsed, total) {
  if (!Number.isFinite(actual) || !Number.isFinite(target) || target <= 0 ||
      !Number.isInteger(total) || !Number.isInteger(elapsed) || elapsed < 1 || elapsed > total) return null;
  const fullWeight = weights ? scheduleWeight(weights,total) : 0;
  const share = fullWeight > 0 ? scheduleWeight(weights,elapsed)/fullWeight : elapsed/total;
  const scheduled = Math.round(target * share);
  const remaining = Math.max(0, target - actual);
  return { scheduled, shortfall: Math.max(0, scheduled - actual), remaining,
    percent: actual * 100 / target, dailyFromToday: Math.ceil(remaining / (total - elapsed + 1)) };
}

// Sensitivity to two observed weekly paces, using complete Tehran days and
// the same merchandise revenue definition as the active goal.
export function revenueScenarios({ actual, target, recent_week, preceding_week }, elapsed, total) {
  if (!revenuePath({actual, target}, elapsed, total) || elapsed < 15 || elapsed >= total ||
      ![recent_week, preceding_week].every(v => Number.isFinite(v) && v > 0)) return null;
  const project = weekly => {
    const end = Math.round(actual + weekly / 7 * (total - elapsed));
    return { end, gap: Math.max(0, target - end) };
  };
  return { recent: project(recent_week), preceding: project(preceding_week) };
}
