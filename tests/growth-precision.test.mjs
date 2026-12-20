import test from 'node:test';
import assert from 'node:assert/strict';
import { evaluate, schedulePairs } from '../src/lib/growth-impact.ts';
import { posterior, interpret } from '../src/lib/growth-memory.ts';
import { planDay, resources } from '../src/lib/growth-target.ts';
import { investigate } from '../src/lib/growth-causes.ts';
import { observedPractice } from '../src/lib/growth-cycle.ts';
import { plusDays } from '../src/lib/coaching.mjs';
const date = '2026-10-01',
  trial = schedulePairs('2026-08-31', () => true, 0);
const days = Array.from({ length: 28 }, (_, i) => ({
  date: plusDays(trial.start, i),
  sales: 100000,
  profit: 20000,
  events: 10,
  valid: true,
  promo: 0,
}));
const plan = { ...trial, design: 'quality', log: Object.fromEntries(days.map((r) => [r.date, 'yes'])) };
test('extra volume, offsetting imbalances and fixed setup cannot establish a method effect', () => {
  for (const offset of [() => 1, (i) => (i % 14 < 7 ? 1 : -1), (i) => (i < 14 ? 1 : -1)]) {
    const changed = days.map((r, i) => {
      const events = 10 + (trial.extra.includes(r.date) ? offset(i) : 0);
      return { ...r, events, profit: events * 2000 };
    });
    assert.equal(evaluate(plan, changed, date, true, false, true).status, 'unclear');
  }
  const fixed = evaluate({ ...plan, setup: 140000 }, days, date, true, false, true);
  assert.equal(fixed.probability, 1);
  assert.equal(fixed.profit, -10000);
  assert.equal(fixed.status, 'unclear');
});
test('posterior and decisions across rare, profitable and zero purchases', () => {
  for (const wins of [0, 1, 2]) {
    const rounds = [1, 2].map((n) => ({
      date: plusDays(date, -n),
      attempts: 100,
      wins: +(n <= wins),
      net: n <= wins ? 10000 : 0,
      late: false,
    }));
    const r = interpret({ contacts: { rounds, last: rounds[0].date, lesson: 'x' } }, date),
      post = posterior(rounds, date);
    assert.ok(Math.abs(post.belowFive - [0.9999528023, 0.9994940865, 0.9973095235][wins]) < 1e-8);
    assert.deepEqual(r.blocked, ['contacts']);
    assert.deepEqual(r.preferred, []);
  }
});
test('same coverage selects higher economic profit after time', () => {
  const c = {
    key: 'contacts',
    attempts: 10,
    wins: 9,
    goods: 10000000,
    profit: 2300000,
    today: 0,
    routine: 0,
    available: 1,
  };
  const b = { ...c, key: 'addons', profit: 1200000 };
  const d = planDay(
    { sales: { extra: 1000000 }, profit: { extra: 250000 } },
    [c, b],
    resources({ minutes: 10, minuteValue: 14000, contactMinutes: 10, addonMinutes: 1 }),
  );
  assert.equal(d.lines[0].key, 'addons');
  assert.equal(d.lines[0].economic, 106000);
});
test('a single stockout cannot dominate fifty lost returning shoppers', () => {
  const w = {
    goods: 100000000,
    orders: 100,
    units: 100,
    priced: 100,
    identified: 100,
    active: 7,
    recorded: true,
    fresh: 50,
    returning: 50,
    profit: 2e7,
    discount: 0,
    cheaper: 0,
    compared: 0,
    pending: 0,
    matchedPrice: 0,
    missing: 0,
    common: 0,
    stockDrop: 0,
    requests: 0,
    expensive: 0,
    lost: 0,
    campaigns: 0,
  };
  const a = {
    ...w,
    goods: 50000000,
    orders: 50,
    priced: 50,
    units: 50,
    returning: 0,
    identified: 50,
    profit: 1e7,
    stockDrop: 1,
    requests: 1,
    lost: 1,
  };
  assert.equal(investigate([a, w])[0].id, 'return');
});
test('partial completion or meaningless text never verifies a management exercise', () => {
  const a = {
    practice: { key: 'money' },
    review: { practiceResult: 'applied', practiceProof: '...' },
    done: 1,
    target: 100,
    checks: [],
  };
  assert.equal(observedPractice(a), false);
  a.done = 100;
  assert.equal(observedPractice(a), false);
  a.review.practiceProof = 'سود را با فروش مقایسه کردم';
  a.done = 1;
  assert.equal(observedPractice(a), false);
});
import { outlook } from '../src/lib/growth-forecast.ts';
test('intermittent weekly estimates use only past business facts, respect missing days and missing costs', () => {
  const rows = Array.from({ length: 147 }, (_, i) => ({
    date: plusDays(date, i - 140),
    sales: i % 7 ? 0 : 10000,
    profit: i % 7 ? 0 : 1000,
    orders: +(i % 7 === 0),
    holiday: false,
    valid: true,
  }));
  const f = outlook(rows, date);
  assert.equal(f.sales, null);
  assert.equal(f.weekly.sales, 10000);
  assert.equal(f.weekly.weak, false);
  assert.equal(f.weekly.profit, 1000);
  assert.equal(f.weekly.n, 6);
  assert.deepEqual(
    outlook(
      rows.map((r, i) => (i >= 140 ? { ...r, sales: 99999, orders: 17 } : r)),
      date,
    ).weekly,
    f.weekly,
  );
  assert.equal(outlook(rows.slice(-42), date).weekly.weak, true);
  assert.equal(
    outlook(
      rows.filter((_, i) => i !== 127),
      date,
    ).weekly,
    null,
  );
  assert.equal(
    outlook(
      rows.map((r, i) => (i === 133 ? { ...r, valid: false } : r)),
      date,
    ).weekly.profit,
    undefined,
  );
  assert.ok(
    outlook(
      rows.map((r, i) => (i >= 119 ? { ...r, orders: 0, sales: 0 } : r)),
      date,
    ).weekly.weak,
  );
});
import { compareActions, ownerOptions } from '../src/lib/growth-board.ts';
import { substantialProof, skillProgress } from '../src/lib/growth-cycle.ts';
import { belowRate } from '../src/lib/growth-memory.ts';
const policy = {
  minutes: 20,
  cash: 100,
  capital: 1000,
  value: 1,
  margin: 0,
  gap: 2000,
  profitGap: 300,
  flex: 0,
  floor: 0,
  blocked: [],
};
const opt = {
  title: 'مقایسه دو گروه',
  minutes: 10,
  cash: 50,
  capital: 500,
  sales: 900,
  gross: 300,
  down: 180,
  separate: false,
};
test('shared weekly comparison enforces overlap, capacity, consent constraints and capital', () => {
  const rows = ownerOptions({ price: opt, training: opt, discount: { ...opt, gross: 60, down: 30 } });
  const alone = compareActions(rows, policy);
  assert.equal(alone.best.rows.length, 1);
  assert.equal(alone.best.net, 240);
  const distinct = rows.map((o) => ({ ...o, separate: true }));
  const both = compareActions(distinct, policy);
  assert.deepEqual(
    [both.best.cash, both.best.capital, both.best.minutes, both.best.sales, both.best.safe],
    [100, 1000, 20, 1800, 240],
  );
  for (const limit of [{ minutes: 19 }, { cash: 99 }, { capital: 999 }, { blocked: ['training'] }]) {
    assert.equal(compareActions(distinct, { ...policy, ...limit }).best.rows.length, 1);
  }
  assert.equal(compareActions(distinct, { ...policy, margin: 30 }).best.rows.length, 0);
  assert.equal(
    compareActions(
      distinct.map((o) => ({ ...o, source: 'messages' })),
      policy,
    ).best.rows.length,
    1,
  );
});
test('shared comparison protects revenue and requires economic gain in both scenarios', () => {
  const x = ownerOptions({
    price: { ...opt, sales: 1000 },
    acquisition: { ...opt, sales: 980, gross: 350, down: 240 },
  });
  const l = { ...policy, profitGap: 400, flex: 2 };
  assert.equal(compareActions(x, l).best.rows[0].key, 'acquisition');
  assert.equal(compareActions(x, { ...l, floor: 51 }).best.rows[0].key, 'price');
  assert.equal(compareActions(x, { ...l, flex: 0 }).best.rows[0].key, 'price');
  assert.equal(
    compareActions(
      x.map((o) => ({ ...o, down: 150 })),
      l,
    ).best.rows[0].key,
    'price',
  );
});
test('management evidence separates repeat entries from distinct dated observations', () => {
  const event = {
    practice: { key: 'time' },
    review: { practiceResult: 'applied', practiceProof: 'امروز با مشتری صحبت کردم' },
    done: 1,
    target: 1,
    due: date,
    closed: date,
    started: date,
    checks: [{ day: date, automatic: false, done: 1 }],
  };
  assert.equal(skillProgress([event, { ...event }]).supported, 1);
  assert.equal(skillProgress([{ ...event, checks: [] }]).supported, 0);
  assert.equal(substantialProof('...'), false);
  assert.equal(substantialProof('انجام شد'), false);
});
test('fractional posterior agrees with analytic cases and respects a store override', () => {
  for (const a of [1, 2.4, 15, 1000]) {
    assert.ok(Math.abs(belowRate(0.5, a, a) - 0.5) < 1e-8);
    assert.ok(Math.abs(belowRate(0.2, 1, a) - (1 - 0.8 ** a)) < 1e-8);
  }
  const rounds = [1, 2].map((n) => ({
    date: plusDays(date, -n),
    attempts: 100,
    wins: 1,
    net: 10000,
    late: false,
  }));
  const r = interpret({ contacts: { rounds, last: rounds[0].date, lesson: 'x' } }, date, { contactFloor: 0 });
  assert.deepEqual(r.blocked, []);
});
test('a short run of favourable weeks does not overrule intermittent outliers or missing sale weeks', () => {
  const rows = Array.from({ length: 147 }, (_, i) => ({
    date: plusDays(date, i - 140),
    sales: i % 7 ? 0 : 10000,
    profit: i % 7 ? 0 : 1000,
    orders: +(i % 7 === 0),
    holiday: false,
    valid: true,
  }));
  for (const x of [
    rows.map((d, i) => (i === 14 ? { ...d, sales: 90000 } : d)),
    rows.map((d, i) => (i === 84 || i === 91 ? { ...d, sales: 0, profit: 0, orders: 0 } : d)),
  ]) {
    const w = outlook(x, date).weekly;
    assert.ok(w.irregular && w.weak);
    assert.equal(w.profit, undefined);
  }
});
