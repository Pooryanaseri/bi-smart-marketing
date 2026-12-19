import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  closeDay,
  dailyPace,
  compareGoal,
  planDay,
  resources,
  guardFor,
  stamp,
  dayBrief,
} from '../src/lib/growth-target.ts';
const M = 1000000;
const g = {
  as_of: '2026-12-12',
  month_start: '2026-09-23',
  month_end: '2026-12-21',
  horizon: 3,
  days_total: 90,
  days_elapsed: 81,
  profit_so_far: 0,
  revenue: { target: 2000 * M, actual: 1200 * M },
  goal: null,
};
const x = {
  today: 0,
  todayProfit: 0,
  activeDays: 14,
  orders: 70,
  recent: 350 * M,
  prior: 280 * M,
  recentProfit: 70 * M,
  priorProfit: 63 * M,
  costsKnown: true,
};
const s = {
  key: 'contacts',
  attempts: 50,
  wins: 10,
  goods: 50 * M,
  profit: 10 * M,
  today: 0,
  routine: 0,
  available: 5,
};
const p = dailyPace(g, x),
  limits = resources({});
const gap = (n) => dailyPace({ ...g, revenue: { target: 500 * M + n, actual: 0 } }, x);
test('equal daily quota from opening balance, same day updates, end scenarios and rollover', () => {
  assert.deepEqual(
    [p.days, p.sales.quota, p.sales.extra, p.ordersNeeded, p.perOrder, p.sales.gap, p.sales.otherGap],
    [10, 80 * M, 30 * M, 6, 3 * M, 300 * M, 400 * M],
  );
  const later = dailyPace({ ...g, revenue: { ...g.revenue, actual: 1260 * M } }, { ...x, today: 60 * M });
  assert.deepEqual(
    [later.sales.quota, later.sales.left, later.sales.extra, later.sales.gap],
    [80 * M, 20 * M, 20 * M, 290 * M],
  );
  assert.match(compareGoal(p, later), /کمتر/);
  assert.match(compareGoal(p, gap(1)), /عوض/);
  assert.equal(dailyPace({ ...g, days_elapsed: 91 }, x), null);
  assert.equal(dailyPace({ ...g, days_elapsed: 90 }, x).sales.left, 800 * M);
  assert.equal(dailyPace({ ...g, revenue: { target: null, actual: 0 } }, x), null);
  assert.equal(planDay(gap(0), [s], limits).lines.length, 0);
});
test('one vs a hundred million short: different commitments and an explicit uncovered amount', () => {
  const small = planDay(gap(M), [s], limits),
    large = planDay(gap(100 * M), [s], limits);
  assert.deepEqual([small.lines[0].count, small.lines[0].assigned, small.residual], [1, 100000, 0]);
  assert.deepEqual([large.lines[0].count, large.lines[0].assigned, large.residual], [5, 5 * M, 5 * M]);
  assert.notEqual(stamp(small, small.lines[0]), stamp(large, large.lines[0]));
  assert.match(dayBrief(large), /بدون برنامه/);
});
test('only surplus activity is credited, minutes and costs used today and minimum margin are binding', () => {
  const r = resources({ minutes: 10, budget: 40000, dailyCash: 50000, contactCost: 10000 });
  const day = planDay(p, [{ ...s, today: 1, routine: 2 }], r);
  assert.deepEqual(
    [day.spent, day.used, day.lines[0].count, day.lines[0].assigned, day.lines[0].profit],
    [40000, 8, 3, 2 * M, 370000],
  );
  assert.equal(planDay(p, [s], { ...r, minMargin: 20 }).lines.length, 0);
  assert.equal(planDay(p, [{ ...s, today: 5 }], r).lines.length, 0);
  assert.equal(planDay(p, [{ ...s, available: 0 }], limits).lines.length, 0);
  assert.equal(planDay(p, [{ ...s, today: 1 }], { ...limits, minutes: 3 }).lines.length, 0);
  assert.equal(planDay(gap(M), [{ ...s, today: 1 }], limits).lines.length, 0);
});
test('profit-only target selects higher net profit per minute, no repetition after stop', () => {
  const q = dailyPace({ ...g, revenue: { target: null, actual: 0 }, goal: { target: 105 * M } }, x);
  const other = { ...s, key: 'addons', profit: 8 * M, goods: 10 * M };
  const day = planDay(q, [s, other], limits);
  assert.equal(day.lines[0].key, 'addons');
  assert.equal(day.lines[0].count, 4);
  assert.equal(day.profitResidual, 0);
  assert.equal(planDay(q, [s, other], limits, '', '', ['addons']).lines[0].key, 'contacts');
  assert.equal(planDay(q, [{ ...s, attempts: 1, wins: 0 }], limits).lines.length, 0);
  const d = planDay(p, [s, other], limits);
  assert.equal(d.used, 15);
  assert.equal(d.residual, 24 * M);
});
test('bad inputs suspend estimates and sparse evidence allows only a free trial', () => {
  for (const guard of [
    guardFor(x, false, false, false),
    guardFor(x, true, true, false),
    guardFor(x, true, false, true),
    guardFor({ ...x, costsKnown: false }, true, false, false),
  ]) {
    assert.ok(guard);
    assert.equal(planDay(p, [s], limits, guard).lines.length, 0);
  }
  const sparse = { ...s, attempts: 0, wins: 0, goods: 0, profit: 0 };
  const d = planDay(p, [sparse, { ...sparse, key: 'addons' }], limits);
  assert.equal(d.lines.length, 1);
  assert.equal(d.lines[0].assigned, 0);
  assert.equal(d.residual, p.sales.extra);
  assert.equal(planDay(p, [sparse], { ...limits, contactCost: 1 }).lines.length, 0);
  assert.equal(planDay(p, [{ ...sparse, attempts: 12 }], limits).lines.length, 0);
});
test('day-end review separates failure to execute from a missed quota and guards repeat advice', () => {
  assert.equal(closeDay(p, x, 5, 5).hold, true);
  assert.match(closeDay(p, x, 1, 5).text, /مانع اجرا/);
  assert.equal(closeDay(p, { ...x, today: 80 * M }, 5, 5).hold, false);
  const profit = dailyPace({ ...g, goal: { target: 110 * M } }, x);
  assert.equal(closeDay(profit, { ...x, today: 80 * M, todayProfit: 10 * M }, 5, 5).hold, true);
  assert.match(closeDay(profit, { ...x, costsKnown: false }, 5, 5).text, /ناقص/);
});
