// «اصلاح مسیر»: once a week (and whenever the month drifts), what to change. Behind: the gap to the goal at today's
// pace, and the app's tools (goalSteps, each with its evidence) that together cover it in the days left; ahead: a
// higher goal, checked against the store's own history (lib/goal-realism.mjs), never imposed. Pure (tests/course.test.mjs).
import { toman } from './explain.mjs';
import { judgeTarget } from './goal-realism.mjs';

const fa = (n) => Math.round(n).toLocaleString('fa-IR');

/**
 * @param {object} s this month's goal status (modules/goals GoalStatus)
 * @param {{ key: string, title: string, href: string, monthly: number, once: number }[]} steps goalSteps of the month
 * @param {{ count: number, median: number | null, best: number | null }} windows the store's past 1-month periods
 * @returns {null | { kind: 'behind', gap: number, picks: { key: string, title: string, href: string, amount: number }[], covered: number, rest: number, lower: number | null }
 *                 | { kind: 'ahead', projection: number, raise: number, fit: ReturnType<typeof judgeTarget> }}
 */
export function courseCorrection(s, steps, windows, margin = 0.1) {   // 0194: the operator's margin (goal_settings)
  if (!s.goal || s.state === 'reached' || s.days_elapsed < 5 || !(Number(s.days_left) > 0)) return null;
  const target = Number(s.goal.target), projection = Number(s.projection), days = Number(s.days_left);
  const share = days / 30;                                     // what a monthly tool can still bring in the days left
  // the tools by profit per minute (0175) until the gap is covered; 0190: each with what it must bring a day
  const cover = (gap) => {
    const picks = [];
    let covered = 0;
    for (const x of steps) {
      if (covered >= gap) break;
      const amount = Math.round(x.monthly * share + x.once);
      if (amount <= 0) continue;
      picks.push({ key: x.key, title: x.title, href: x.href, amount, perDay: Math.round(amount / days), minutes: x.minutes ?? null });
      covered += amount;
    }
    return { picks, covered: Math.round(Math.min(covered, gap)), rest: Math.round(Math.max(gap - covered, 0)) };
  };
  if (projection < target * 0.97) {
    const gap = target - projection;
    const c = cover(gap);
    // 0176: an honest early warning — when even the tools cannot cover the gap and a third of the period is gone, a
    // goal the store can reach (today's pace + what the tools cover), offered, never imposed
    const lower = c.rest > 0 && Number(s.time_pct) >= 33 ? Math.max(Math.round((projection + c.covered) / 100000) * 100000, 100000) : null;
    return { kind: 'behind', gap: Math.round(gap), ...c, lower: lower != null && lower < target ? lower : null };
  }
  // 0190: on track but with less than the 10% margin the app keeps: the same tools, to win the margin back early
  if (projection < target * (1 + margin)) {
    const gap = target * (1 + margin) - projection;
    return { kind: 'thin', gap: Math.round(gap), ...cover(gap), lower: null, margin };
  }
  if (projection > target * 1.2) {
    const raise = Math.round(projection / 100000) * 100000;
    const fit = judgeTarget(raise, { baseline: Number(s.proposal.baseline), proposed: s.proposal.proposed == null ? null : Number(s.proposal.proposed) }, windows);
    return { kind: 'ahead', projection: Math.round(projection), raise, fit };
  }
  return null;
}

/** The correction in one line, for the card's title. */
export function courseLine(c) {
  if (!c) return null;
  if (c.kind === 'ahead') return `با همین روند تا پایان دوره حدود ${toman(c.projection)} سود می‌ماند؛ بیشتر از هدف. هدف را بالاتر ببرید؟`;
  if (c.kind === 'thin') {
    return `با همین روند به هدف می‌رسید، ولی حاشیه اطمینان کمتر از ${fa((c.margin ?? 0.1) * 100)}٪ است (حدود ${toman(c.gap)} کم). `
      + (c.rest > 0 ? `کارهای زیر حدود ${toman(c.covered)} از آن را برمی‌گردانند.` : 'کارهای زیر حاشیه را برمی‌گردانند؛ همین حالا، نه وقتی هدف در خطر است.');
  }
  if (c.rest > 0 && c.lower) {
    return `با همین روند ${toman(c.gap)} از هدف کم می‌آید و کارهای زیر فقط حدود ${toman(c.covered)} آن را جبران می‌کنند. صادقانه: این هدف دیگر دست‌یافتنی نیست؛ `
      + `هدف واقع‌بینانه با همین کارها حدود ${toman(c.lower)} است. بهتر است الان عوضش کنید تا آخر دوره غافلگیر نشوید.`;
  }
  return c.rest > 0
    ? `با همین روند ${toman(c.gap)} از هدف کم می‌آید. کارهای زیر حدود ${toman(c.covered)} آن را جبران می‌کنند؛ ${toman(c.rest)} می‌ماند.`
    : `با همین روند ${toman(c.gap)} از هدف کم می‌آید. ${fa(c.picks.length)} کار زیر آن را جبران می‌کند.`;
}
