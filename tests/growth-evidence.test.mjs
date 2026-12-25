import test from 'node:test';
import assert from 'node:assert/strict';
import { liveGoal } from '../src/lib/growth-pulse.ts';
import { marketSignals } from '../src/lib/growth-adaptation.ts';
import { weekdaySchedule, revenuePath } from '../src/lib/revenue-path.mjs';
import { forecastGate, economicEffect, acquisitionTrial } from '../src/lib/growth-evidence.ts';
test('period 91, day five: same fresh weekday path on home and coaching despite cached gap', () => {
  const weights = weekdaySchedule(Array(12).fill([1, 1, 1, 1, 1, 3, 4]).flat());
  const g = {
    as_of: '2026-12-05',
    month_start: '2026-12-01',
    month_end: '2027-03-01',
    days_elapsed: 5,
    days_total: 91,
    revenue: { actual: 35e6, target: 900e6, weights },
  };
  const f = { day: g.as_of, salesCount: 0, cue: 'gap', actual: 0 };
  assert.equal(revenuePath(g.revenue, 5, 91).shortfall, 0);
  assert.equal(liveGoal(f, g, false).cue, 'start');
  assert.equal(liveGoal(f, g, false).actual, 35e6);
  assert.equal(
    liveGoal({ ...f, cue: 'start' }, { ...g, revenue: { ...g.revenue, weights: null } }, false).cue,
    'gap',
  );
  assert.equal(liveGoal({ ...f, cue: 'weekly' }, g, true).cue, 'weekly');
  assert.equal(liveGoal({ ...f, day: '2026-12-06', cue: 'verify' }, g, false).cue, 'verify');
  assert.equal(
    liveGoal(f, { ...g, revenue: { target: null }, profit_so_far: 30e6, goal: { target: 900e6 } }, false).cue,
    'gap',
  );
});
test('nominal gains, matched volumes and data coverage', () => {
  const priorWeek = { n: 20, days: 6, sales: 200, profit: 20 };
  const x = { priorWeek, nowWeek: { ...priorWeek, n: 18, sales: 216 } };
  assert.equal(marketSignals(x).change, 'nominal');
  const nowWeek = { ...priorWeek, sales: 216, profit: 22 };
  assert.equal(marketSignals({ priorWeek, nowWeek, volumeRatio: 0.95 }).change, 'nominal');
  assert.equal(marketSignals({ priorWeek, nowWeek, volumeRatio: null }).change, '');
  assert.equal(marketSignals({ ...x, nowWeek: { ...nowWeek, identified: 11 } }).change, 'identity');
  assert.equal(marketSignals({ ...x, nowWeek: { ...nowWeek, identified: 12 } }).change, '');
});
test('independent weekly forecast gating', () => {
  const gate = (age, error = 0.1, points = [1, 2, 3, 4]) => forecastGate('2026-12-10', age, error, points);
  assert.equal(gate('2026-12-03'), '');
  for (const v of [
    gate('2026-12-02'),
    gate('2026-12-11'),
    gate('2026-12-09', 0.3),
    gate('2026-12-09', null),
    gate('2026-12-09', 0.1, [1]),
  ])
    assert.ok(v);
});
test('global holdout net after additional costs only and uncertain outcomes', () => {
  const h = { status: 'measured', marketed: 100, net_lo: 20, net_hi: 40, total_incremental_net: 3000 };
  assert.equal(economicEffect(h, [0, 100, 100]).status, 'positive');
  assert.equal(economicEffect(h, [3000, 0, 0]).status, 'unknown');
  assert.equal(economicEffect(h, [4500, 0, 0]).status, 'negative');
  assert.equal(economicEffect(h, [0, -1, 0]), null);
  assert.equal(economicEffect({ ...h, status: 'insufficient' }, [0, 0, 0]), null);
});
test('acquisition experiment requires evidence and known sources', () => {
  const r = { channel: 'direct', spend: 100, new_customers: 10, ltv_cac: 3, cac: 10 };
  assert.equal(acquisitionTrial([r]).source, r);
  assert.equal(acquisitionTrial([r, { ...r, channel: 'unknown' }]).source, null);
  assert.equal(acquisitionTrial([{ ...r, new_customers: 9 }]).source, null);
});
import { dailyPace } from '../src/lib/growth-target.ts';
test('no extra sale demanded after meeting weighted cumulative share. Backlogs stay spread out', () => {
  const weights = weekdaySchedule(Array(12).fill([1, 1, 1, 1, 1, 3, 4]).flat());
  const g = {
    as_of: '2026-12-05',
    month_start: '2026-12-01',
    month_end: '2027-03-01',
    days_elapsed: 5,
    days_total: 91,
    revenue: { actual: 35e6, target: 900e6, weights },
  };
  const x = { today: 0, todayProfit: 0, orders: 0, recent: 0, prior: 0 };
  assert.equal(dailyPace(g, x).sales.left, 0);
  assert.equal(dailyPace(g, { ...x, today: 35e6 }).sales.extra, 0);
  assert.equal(
    dailyPace({ ...g, revenue: { ...g.revenue, actual: 0 } }, x).sales.left,
    Math.ceil(900e6 / 87),
  );
  assert.equal(dailyPace({ ...g, revenue: { ...g.revenue, actual: 60e6, weights: null } }, x).sales.left, 0);
});
