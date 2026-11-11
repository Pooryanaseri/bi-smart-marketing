// lib/course.mjs: behind -> the tools that cover the gap in the days left; ahead -> a higher goal checked on history.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { courseCorrection, courseLine } from '../src/lib/course.mjs';

const base = { goal: { target: 30_000_000 }, state: 'behind', days_elapsed: 15, days_left: 15, proposal: { baseline: 25_000_000, proposed: 30_000_000 } };
const steps = [
  { key: 'winback', title: 'پیام بازگشت', href: '/#money-h', monthly: 4_000_000, once: 0 },
  { key: 'markdown', title: 'تخفیف کالای راکد', href: '/pricing', monthly: 0, once: 1_500_000 },
  { key: 'calls', title: 'پیام شخصی', href: '/#calls-h', monthly: 1_000_000, once: 0 },
];
const w = { count: 12, median: 0.02, best: 0.3 };

test('behind: the tools, in their order, until the gap is covered in the days left', () => {
  const c = courseCorrection({ ...base, projection: 27_000_000 }, steps, w);
  assert.equal(c.kind, 'behind');
  assert.equal(c.gap, 3_000_000);
  assert.deepEqual(c.picks.map((p) => [p.key, p.amount]), [['winback', 2_000_000], ['markdown', 1_500_000]], 'half a month of 4M, then the one-off');
  assert.equal(c.rest, 0);
  const far = courseCorrection({ ...base, projection: 20_000_000 }, steps, w);
  assert.equal(far.rest, 6_000_000, '10M gap - (2M + 1.5M + 0.5M): what the tools cannot cover is said');
  assert.match(courseLine(far), /می‌ماند/);
});

test('ahead: a higher goal, judged on the store\'s history; on track or too early: nothing', () => {
  const c = courseCorrection({ ...base, state: 'ahead', projection: 37_000_000 }, steps, w);
  assert.equal(c.kind, 'ahead');
  assert.equal(c.raise, 37_000_000);
  assert.ok(c.fit, 'judged');
  assert.equal(courseCorrection({ ...base, projection: 34_000_000 }, steps, w), null, '10% to 20% over the goal: on track with the margin');
  assert.equal(courseCorrection({ ...base, projection: 1, days_elapsed: 3 }, steps, w), null, 'the first days say nothing');
  assert.equal(courseCorrection({ ...base, goal: null, projection: 1 }, steps, w), null);
});

test('0176: an honest early warning — beyond the tools and a third of the period gone, a goal the store can reach is offered', () => {
  // far behind, half the period gone (base: 15 of 30 days): 20M pace + 4M the tools cover = 24M
  const late = courseCorrection({ ...base, projection: 20_000_000, time_pct: 50 }, steps, w);
  assert.equal(late.lower, 24_000_000);
  assert.match(courseLine(late), /دیگر دست‌یافتنی نیست.*۲۴ میلیون تومان/);
  // the same gap in the first third: the tools first, no lower goal yet
  const early = courseCorrection({ ...base, projection: 20_000_000, time_pct: 20 }, steps, w);
  assert.equal(early.lower, null);
  assert.match(courseLine(early), /می‌ماند/);
  // coverable: never a lower goal
  assert.equal(courseCorrection({ ...base, projection: 27_000_000, time_pct: 60 }, steps, w).lower, null);
});

test('0190: on track but under the 10% margin -> «حاشیه کم» with the tools and what each must bring a day', () => {
  const c = courseCorrection({ ...base, projection: 30_500_000 }, steps, w);
  assert.equal(c.kind, 'thin');
  assert.equal(c.gap, 2_500_000);                                       // 33M (goal + 10%) - 30.5M
  assert.deepEqual(c.picks.map((p) => [p.key, p.amount, p.perDay]), [['winback', 2_000_000, 133_333], ['markdown', 1_500_000, 100_000]]);
  assert.match(courseLine(c), /حاشیه اطمینان کمتر از ۱۰٪/);
  const b = courseCorrection({ ...base, projection: 27_000_000 }, steps, w);
  assert.ok(b.picks.every((p) => p.perDay === Math.round(p.amount / 15)));
});
