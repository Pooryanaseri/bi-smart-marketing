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
export function courseCorrection(s, steps, windows) {
  if (!s.goal || s.state === 'reached' || s.days_elapsed < 5 || !(Number(s.days_left) > 0)) return null;
  const target = Number(s.goal.target), projection = Number(s.projection);
  if (projection < target * 0.97) {
    const gap = target - projection;
    const share = Number(s.days_left) / 30;                    // what a monthly tool can still bring in the days left
    const picks = [];
    let covered = 0;
    for (const x of steps) {
      if (covered >= gap) break;
      const amount = Math.round(x.monthly * share + x.once);
      if (amount <= 0) continue;
      picks.push({ key: x.key, title: x.title, href: x.href, amount, minutes: x.minutes ?? null });   // 0175: steps come by profit per minute
      covered += amount;
    }
    const rest = Math.round(Math.max(gap - covered, 0));
    // 0176: an honest early warning — when even the tools cannot cover the gap and a third of the period is gone, a
    // goal the store can reach (today's pace + what the tools cover), offered, never imposed
    const lower = rest > 0 && Number(s.time_pct) >= 33 ? Math.max(Math.round((projection + Math.min(covered, gap)) / 100000) * 100000, 100000) : null;
    return { kind: 'behind', gap: Math.round(gap), picks, covered: Math.round(Math.min(covered, gap)), rest, lower: lower != null && lower < target ? lower : null };
  }
  if (projection > target * 1.1) {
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
  if (c.rest > 0 && c.lower) {
    return `با همین روند ${toman(c.gap)} از هدف کم می‌آید و کارهای زیر فقط حدود ${toman(c.covered)} آن را جبران می‌کنند. صادقانه: این هدف دیگر دست‌یافتنی نیست؛ `
      + `هدف واقع‌بینانه با همین کارها حدود ${toman(c.lower)} است. بهتر است الان عوضش کنید تا آخر دوره غافلگیر نشوید.`;
  }
  return c.rest > 0
    ? `با همین روند ${toman(c.gap)} از هدف کم می‌آید. کارهای زیر حدود ${toman(c.covered)} آن را جبران می‌کنند؛ ${toman(c.rest)} می‌ماند.`
    : `با همین روند ${toman(c.gap)} از هدف کم می‌آید. ${fa(c.picks.length)} کار زیر آن را جبران می‌کند.`;
}
