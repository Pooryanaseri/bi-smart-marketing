// «برنامه امروز»: the day's actions toward the goal, in the order of the profit each brings, with how much of today's
// need they cover. Pure (tested in tests/dayplan.test.mjs): every amount comes from the app's own estimates.
import { toman } from './explain.mjs';

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });

/**
 * in: { needed (today's profit to stay on goal, or a normal day's profit), source: 'goal'|'normal',
 *       suggestions: [{id, title, expected}] (pending, no incentive), review: number (pending with money: decided one by one),
 *       winback: {expected, people} | null, calls: {count, expected} | null, till: {expected, with, product} | null }
 * out: { items: [{kind, id?, title, expected, bulk}], expected, coverage (0..), headline }
 * bulk: approved by the one tap (suggestions, the win-back campaign); the rest are things to do by hand today.
 */
export function buildDayPlan(x) {
  const items = [];
  for (const s of x.suggestions ?? []) if (Number(s.expected) > 0) items.push({ kind: 'suggestion', id: s.id, title: s.title, expected: Math.round(Number(s.expected)), bulk: true });
  if (x.winback && Number(x.winback.expected) > 0) {
    items.push({ kind: 'winback', title: `پیام بازگشت به ${intFmt.format(x.winback.people)} مشتری در حال رفتن (بدون تخفیف)`, expected: Math.round(Number(x.winback.expected)), bulk: true });
  }
  if (x.calls && x.calls.count > 0 && Number(x.calls.expected) > 0) {
    items.push({ kind: 'calls', title: `پیام شخصی به ${intFmt.format(x.calls.count)} مشتری همیشگی که مدتی نیامده‌اند`, expected: Math.round(Number(x.calls.expected)), bulk: false });
  }
  if (x.till && Number(x.till.expected) > 0) {
    items.push({ kind: 'till', title: `سر صندوق: هر کی ${x.till.with} برد، ${x.till.product} را پیشنهاد بده`, expected: Math.round(Number(x.till.expected)), bulk: false });
  }
  items.sort((a, b) => b.expected - a.expected);
  // Only the till estimate is expressed per trading day. Audience overlap and
  // conversion windows for the other actions are unknown.
  const expected = items.length === 1 && items[0].kind === 'till' ? items[0].expected : null;
  const needed = Number(x.needed) > 0 ? Number(x.needed) : null;
  const coverage = expected !== null && needed !== null ? expected / needed : null;
  const headline = !items.length ? 'امروز کار آماده‌ای برای سود بیشتر نیست.'
    : expected === null ? 'برآورد هر اقدام را جدا ببینید. زمان اثر و مشتریان مشترک اجازه محاسبه سهم کل برنامه از سود امروز را نمی‌دهند.'
    : `سود برآوردی فروش مکمل در یک روز کاری: ${toman(expected)}.`;
  return { items, expected, coverage, headline, bulkCount: items.filter((i) => i.bulk).length, review: x.review ?? 0 };
}
