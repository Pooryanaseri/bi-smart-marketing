import { test } from 'node:test';
import assert from 'node:assert/strict';
import { planDay, dailyPace, resources, stamp } from '../src/lib/growth-target.ts';
import { investigate } from '../src/lib/growth-causes.ts';
import { evaluate, schedulePairs, arm, probability, historical } from '../src/lib/growth-impact.ts';
import { plusDays } from '../src/lib/coaching.mjs';
import { growthIntent, coachResponse } from '../src/lib/growth-guidance.ts';
const M = 1000000;
const g = {
  as_of: '2026-12-12',
  month_start: '2026-09-23',
  month_end: '2026-12-21',
  horizon: 3,
  days_total: 90,
  days_elapsed: 81,
  profit_so_far: 200 * M,
  revenue: { target: 1740 * M, actual: 1200 * M },
  goal: { target: 310 * M },
};
const x = {
  today: 0,
  todayProfit: 0,
  activeDays: 14,
  orders: 140,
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
  profit: 5 * M,
  today: 0,
  routine: 0,
  available: 5,
};
const a = { ...s, key: 'addons', goods: 20 * M, profit: 10 * M, available: 10 },
  p = dailyPace(g, x);
test('equal revenue coverage prefers covering profit too; cash cannot be spent twice', () => {
  const d = planDay(p, [s, a], resources({ minutes: 10 }));
  assert.deepEqual([d.residual, d.profitResidual, d.used], [0, 0, 9]);
  assert.deepEqual(
    d.lines.map((l) => l.count),
    [2, 5],
  );
  const paid = planDay(
    p,
    [s, a],
    resources({ minutes: 10, dailyCash: 10000, contactCost: 10000, addonCost: 1000 }),
  );
  assert.deepEqual(
    [paid.lines.length, paid.lines[0].key, paid.spent, paid.lines[0].profit, paid.residual, paid.profitResidual],
    [1, 'addons', 10000, 1990000, 0, 0],
  );
  const print = stamp(d, d.lines[0]);
  d.lines[1].count++;
  assert.notEqual(print, stamp(d, d.lines[0]));
});
test('allocation agrees with independent integer reference across tight time, budget and margin limits', () => {
  for (const minutes of [1, 3, 7, 10, 12, 23])
    for (const budget of [0, 4000, 10000, 15000, 60000])
      for (const minMargin of [0, 10, 35]) {
        const d = planDay(
          p,
          [a, s],
          resources({ minutes, dailyCash: budget, contactCost: 10000, addonCost: 1000, minMargin }),
        );
        const solutions = [];
        for (let i = 0; i <= 5; i++)
          for (let j = 0; j <= 10; j++) {
            const cash = i * 10000 + j * 1000,
              t = i * 2 + j;
            if (t > minutes || cash > budget || (i && minMargin > 9) || (j && minMargin > 49.75)) continue;
            solutions.push([
              Math.max(0, 4 * M - i * M - j * 400000),
              Math.max(0, M - 90000 * i - 199000 * j),
              t,
              cash,
            ]);
          }
        const best = solutions.sort((a, b) => a[0] - b[0] || a[1] - b[1] || a[2] - b[2] || a[3] - b[3])[0];
        assert.deepEqual([d.residual, d.profitResidual, d.used, d.spent], best);
      }
});
const w = {
  orders: 50,
  goods: 500000,
  profit: 60000,
  discount: 100,
  identified: 50,
  active: 7,
  returning: 35,
  fresh: 15,
  units: 100,
  missing: 0,
  priced: 50,
  requests: 20,
  pending: 1,
  lost: 0,
  expensive: 1,
  stockDrop: 0,
  common: 4,
  matchedPrice: 3000,
  cheaper: 1,
  compared: 5,
  campaigns: 0,
  recorded: true,
};
test('diagnosis uses matched items and disconfirming evidence; clocks and missing identity matter', () => {
  const now = {
    ...w,
    goods: 300000,
    orders: 40,
    priced: 40,
    identified: 20,
    returning: 12,
    lost: 5,
    stockDrop: 2,
    expensive: 6,
    matchedPrice: 3600,
  };
  const roots = investigate([now, w]);
  assert.equal(roots[0].id, 'stock');
  assert.equal(roots.find((r) => r.id === 'return').strength, 0);
  assert.equal(roots.find((r) => r.id === 'price').strength, 2);
  assert.ok(roots.every((r) => r.against && r.test && r.support));
  assert.ok(investigate([{ ...now, campaigns: 1 }, w]).every((r) => r.strength <= 1));
  assert.equal(investigate([{ ...now, recorded: false }, w])[0].id, 'data');
  const msg = 'مربی رشد، ریشه افت فروش چیست؟';
  assert.ok(growthIntent(msg, []));
  assert.match(
    coachResponse(msg, { active: null, history: [] }, { roots, plan: { choice: 'stock' } }, g.as_of),
    /کسری کالا/,
  );
});
let turn = 0;
const exp = schedulePairs('2026-01-30', () => !!(turn++ % 2), 100);
const days = Array.from({ length: 28 }, (_, i) => {
  const date = plusDays(exp.start, i),
    active = exp.extra.includes(date);
  return {
    date,
    sales: active ? 12000 : 10000,
    profit: active ? 1600 : 1100,
    orders: 5,
    events: active ? 2 : 1,
    valid: true,
    promo: 0,
    discount: 50,
    identified: 4,
  };
});
test('fixed matched weekday schedule, exact paired inference after costs and no early conclusions', () => {
  assert.equal(exp.extra.length, 14);
  assert.equal(arm(exp, '2026-01-30'), 'خارج از روزهای مقایسه');
  assert.equal(probability(Array(14).fill(1)), 2 / 16384);
  assert.equal(probability(Array(14).fill(0)), 1);
  const end = days[27].date;
  assert.equal(evaluate(exp, days, end, true).status, 'unclear');
  const out = evaluate(exp, days, end, true, false, true);
  assert.equal(out.status, 'gain');
  assert.equal(out.profit, 400);
  assert.equal(out.sales, 2000);
  assert.equal(evaluate({ ...exp, cost: 600 }, days, end, true, false, true).status, 'loss');
  assert.equal(evaluate(exp, days, days[26].date, true).status, 'pending');
  assert.equal(evaluate(exp, days.slice(1), end, true).status, 'pending');
  assert.equal(evaluate(exp, days, end, true, true).status, 'unclear');
  assert.equal(
    evaluate(
      exp,
      days.map((r) => ({ ...r, events: 1 })),
      end,
      true,
    ).status,
    'unclear',
  );
  assert.equal(
    evaluate(
      exp,
      days.map((r) => ({ ...r, promo: 1 })),
      end,
      true,
    ).status,
    'unclear',
  );
  assert.equal(
    evaluate(
      exp,
      days.map((r) => ({ ...r, valid: false })),
      end,
      true,
    ).status,
    'pending',
  );
});
test('observational comparison uses only same weekdays and never claims causal credit', () => {
  const ref = days.map((r, i) => ({ ...r, sales: (i % 7) * 10000, profit: 1000 }));
  const date = plusDays(exp.start, 28),
    series = [...ref, { ...days[0], date, sales: 400, profit: 1800 }];
  const out = historical(series, date, date, true, 200);
  assert.equal(out.status, 'observed');
  assert.equal(out.sales, 400);
  assert.equal(out.profit, 600);
  assert.equal(historical(series, date, date, true).profit, undefined);
  assert.equal(historical(series.slice(2), date, date, true).status, 'pending');
});
