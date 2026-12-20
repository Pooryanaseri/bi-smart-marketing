import { test } from 'node:test';
import assert from 'node:assert/strict';
import { outlook } from '../src/lib/growth-forecast.ts';
import { schedulePairs, evaluate } from '../src/lib/growth-impact.ts';
import { planDay, resources, closeDay, dailyPace } from '../src/lib/growth-target.ts';
import { remember, interpret, posterior } from '../src/lib/growth-memory.ts';
import { managerCycle, cycleStats, observedPractice } from '../src/lib/growth-cycle.ts';
import { investigate, drivers } from '../src/lib/growth-causes.ts';
import { parseLimits, scenario } from '../src/lib/growth-dialog.ts';
import { plusDays } from '../src/lib/coaching.mjs';
import { contextEvidence, segmentEvidence } from '../src/modules/coaching/contexts.ts';
import { forecastForGoal } from '../src/modules/coaching/forecast-data.ts';
import { client, asClaims, ownerOf } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const date = '2026-10-01',
  rows = Array.from({ length: 147 }, (_, i) => ({
    date: plusDays(date, i - 140),
    sales: 1000 + 1000 * (i % 7),
    profit: 100 + 100 * (i % 7),
    orders: 20,
    valid: true,
    holiday: false,
  }));
const pace = { sales: { extra: 1e6 }, profit: { extra: 200000 } };
const contact = {
  key: 'contacts',
  attempts: 10,
  wins: 2,
  goods: 10e6,
  profit: 1e6,
  today: 0,
  routine: 0,
  available: 4,
};
const addon = { ...contact, key: 'addons', goods: 9.8e6, profit: 1000010 };
const limits = resources({ minutes: 2, addonMinutes: 2 });
test('rolling origin holds out 28 days, ignores future amounts and recognises weekday seasonality', () => {
  const f = outlook(rows, date);
  assert.equal(f.sales.n, 28);
  assert.equal(f.sales.point, 1000);
  assert.equal(f.sales.wape, 0);
  assert.ok(f.sales.base > 0.3);
  assert.equal(f.profit.weak, false);
  assert.deepEqual(
    outlook(
      rows.map((x, i) => (i < 140 ? x : { ...x, sales: 9999999, profit: 9000 })),
      date,
    ),
    f,
  );
  assert.equal(outlook(rows.slice(-70), date).sales, null);
  const changed = outlook(
    rows.map((x, i) => (i === 139 ? { ...x, sales: 80000 } : x)),
    date,
  );
  assert.match(changed.alarm, /غیرعادی/);
  assert.equal(changed.sales.name, f.sales.name);
  const missing = outlook(
    rows.map((x, i) => (i === 139 ? { ...x, valid: false } : x)),
    date,
  );
  assert.equal(missing.profit, null);
  assert.ok(missing.sales);
});
test('a sustained level change adapts the estimate but suspends trust until fresh validation', () => {
  const recent = (n, factor, holiday = false) =>
    outlook(
      rows.map((r, i) =>
        i >= 140 - n && i < 140 ? { ...r, sales: r.sales * factor, profit: r.profit * factor, holiday } : r,
      ),
      date,
    );
  assert.equal(recent(2, 0.3).sales.shift, null);
  assert.equal(recent(3, 0.3, true).sales.shift, null);
  for (const factor of [0.3, 2]) {
    const r = recent(3, factor);
    assert.equal(r.sales.shift, factor < 1 ? 'down' : 'up');
    assert.equal(r.sales.point, 1000 * factor);
    assert.equal(r.sales.weak, true);
    assert.equal(r.profit.weak, true);
    assert.equal(recent(9, factor).sales.weak, true);
    assert.equal(recent(11, factor).sales.weak, false);
    for (const n of [16, 28, 34, 41]) assert.equal(recent(n, factor).sales.point, 1000 * factor);
  }
  assert.equal(recent(3, 0).sales.weak, true);
});
test('no uncertain revenue promise, no paid escalation or advice on closed days', () => {
  const poor = outlook(
    rows.map((r, i) => (i >= 112 && i % 3 === 0 ? { ...r, sales: 500000 } : r)),
    date,
  );
  assert.ok(poor.sales.weak);
  const p = dailyPace(
    {
      as_of: date,
      month_start: date,
      month_end: date,
      days_elapsed: 1,
      days_total: 1,
      revenue: { target: 100000, actual: 0 },
    },
    { recent: 700, prior: 700, orders: 7, today: 0 },
    poor,
  );
  assert.ok(p.uncertain);
  const f = planDay(p, [contact], limits);
  assert.equal(f.lines[0].count, 1);
  assert.equal(f.lines[0].sales, 0);
  assert.equal(planDay(p, [contact], { ...limits, budget: 2000, contactCost: 5 }).lines.length, 0);
  assert.match(planDay({ ...pace, forecast: { holiday: true } }, [contact], limits).guard, /تعطیل/);
});
test('giving away 20,000 for one toman fails; a meaningful gain must survive risk and time costs', () => {
  assert.equal(planDay(pace, [contact, addon], limits).lines[0].key, 'contacts');
  const good = { ...addon, profit: 3e6 };
  assert.equal(planDay(pace, [good, contact], limits).trade.sales, 20000);
  assert.equal(planDay(pace, [good, contact], { ...limits, minGain: 210000 }).trade, undefined);
  assert.equal(planDay(pace, [good, contact], { ...limits, caution: { addons: 0.1 } }).trade, undefined);
  assert.equal(planDay(pace, [contact], { ...limits, minuteValue: 50000 }).lines.length, 0);
});
const study = schedulePairs('2026-01-30', () => true, 100);
const days = Array.from({ length: 28 }, (_, i) => {
  const date = plusDays(study.start, i),
    active = study.extra.includes(date);
  return { date, sales: active ? 50000 : 49000, profit: active ? 11000 : 10000, events: 5, valid: true, promo: 0 };
});
const log = Object.fromEntries(days.map((r) => [r.date, 'yes']));
const result = (options, series = days) =>
  evaluate({ ...study, ...options }, series, days.at(-1).date, true, false, true);
test('equal volume can show a verified quality effect, not a volume effect', () => {
  const study = { design: 'quality', log, newCost: 200, setup: 1400 };
  const q = result(study);
  assert.equal(q.status, 'gain');
  assert.equal(q.profit, 400);
  assert.equal(q.deltaCost, 8400);
  assert.equal(q.roi, 67);
  assert.equal(result({ ...study, log: {} }).status, 'unclear');
  assert.equal(result({ ...study, log: { ...log, [days[2].date]: 'no' } }).status, 'unclear');
  assert.equal(result({ ...study, newCost: 400 }).status, 'loss');
  assert.equal(result({ design: 'strategy', log }).status, 'gain');
  assert.equal(result({ design: 'volume' }).status, 'unclear');
  const more = (n) =>
    days.map((r) => ({ ...r, events: r.events + Number(studyIndex(r) >= 0 && studyIndex(r) < n) }));
  function studyIndex(r) {
    return Object.keys(log)
      .filter((_, i) => i % 14 >= 7)
      .indexOf(r.date);
  }
  assert.equal(result({ design: 'volume' }, more(1)).status, 'unclear');
  assert.equal(result({ design: 'volume' }, more(14)).status, 'gain');
  assert.equal(result(study, more(14)).status, 'unclear');
});
const week = {
  goods: 5e6,
  orders: 50,
  active: 7,
  priced: 50,
  identified: 50,
  returning: 35,
  fresh: 15,
  campaigns: 0,
  recorded: true,
  units: 100,
  requests: 0,
  pending: 0,
  lost: 0,
  expensive: 0,
  stockDrop: 0,
  common: 0,
  matchedPrice: 0,
  cheaper: 0,
  compared: 0,
  missing: 0,
  profit: 50000,
  discount: 0,
};
test('buyer bounds preserve robust evidence, reject overlap, and decomposed amounts reconcile', () => {
  const now = { ...week, orders: 30, priced: 30, identified: 29, returning: 14, goods: 3.3e6 };
  const assess = (a, b) => investigate([a, b]).find((r) => r.id === 'return').strength;
  assert.equal(assess(now, week), 2);
  assert.equal(assess(now, { ...week, returning: 15 }), 0);
  const parts = drivers([now, week]);
  assert.equal(parts[0].share, 100);
  assert.equal(
    parts.reduce((n, x) => n + x.amount, 0),
    now.goods - week.goods,
  );
  assert.deepEqual(drivers([{ ...now, recorded: false }, week]), []);
});
const past = (age, n = 1) => ({
  focus: 'orders',
  started: plusDays(date, -age),
  due: plusDays(date, -age),
  closed: date,
  checks: [],
  done: n,
  target: n,
  confidence: 8,
  assignment: { key: 'contacts', count: n, cost: 0 },
  counter: 'contacts',
  review: {
    lesson: 'test',
    decision: 'repeat',
    outcome: 'miss',
    linked: [{ key: 'contacts', n, wins: 0, profit: 0 }],
    finalDay: { costsKnown: true },
  },
});
test('recency, sample size, shifts in demand and separate decisions for bundles', () => {
  const get = (n) => interpret([past(2, n), past(1, n)].reduce(remember, {}), date);
  assert.equal(get(1).caps.contacts, 1);
  assert.deepEqual(get(100).blocked, ['contacts']);
  const row = { date, attempts: 20, wins: 6 };
  assert.equal(posterior([row], date).effective, 20);
  assert.equal(posterior([row], plusDays(date, 30)).effective, 10);
  const drift = interpret(
    {
      contacts: {
        last: date,
        rounds: [1, 2, 3, 4].map((i) => ({ ...row, date: plusDays(date, -i), wins: i <= 2 ? 1 : 18, net: 100 })),
      },
    },
    date,
  );
  assert.equal(drift.caps.contacts, 1);
  const a = past(1);
  a.bundle = [a.assignment, { key: 'addons', count: 1, cost: 0 }];
  a.review.linked.push({ key: 'addons', n: 1, wins: 1, profit: 5000 });
  a.review.decision = 'adapt';
  a.review.decisions = { contacts: 'adapt', addons: 'repeat' };
  assert.deepEqual(interpret(remember({}, a), date).blocked, ['contacts']);
});
test('confidence, real progress, barriers, evidence and next appointment inform the next practice', () => {
  const a = past(1);
  a.done = 0;
  a.practice = { key: 'time' };
  a.review.practiceResult = 'applied';
  a.review.practiceProof = 'در آغاز روز';
  a.review.nextPractice = 'زمان مشخص';
  const j = { history: [a, { ...a, due: plusDays(date, -2) }], profile: { team: 1 } };
  const m = managerCycle(j, 'orders', date);
  assert.ok(m.smaller);
  assert.equal(m.key, 'time');
  assert.equal(m.successes, 0);
  assert.match(m.prompt, /زمان مشخص/);
  a.done = 1;
  assert.ok(observedPractice(a));
  a.checks = [{ barrier: 'worry', automatic: false }];
  assert.equal(managerCycle({ ...j, active: a }, 'orders', date).key, 'worry');
  const p = { sales: { quota: 100 }, profit: { quota: 20 }, target: 1000, start: date };
  a.baseline = { pace: p };
  a.review.result = { pace: p };
  a.review.finalDay = closeDay(p, { today: 90, todayProfit: 21, costsKnown: true }, 1, 1);
  assert.equal(cycleStats([a], date).met, 0);
  a.review.result = { pace: { ...p, target: 500 } };
  assert.equal(cycleStats([a], date).days, 0);
});
test('economic preview never interprets decimal budgets as a larger integer or drops unconfirmed limits after a why', () => {
  assert.ok(parseLimits('بودجه ۱,۵ میلیون تومان').question);
  const turns = [
    { role: 'assistant', text: 'مربی رشد · بررسی ' + date + ' · ۲ دقیقه، بدون تماس.' },
    { role: 'user', text: 'چرا؟' },
    { role: 'assistant', text: 'مربی رشد · علت' },
  ];
  assert.deepEqual(scenario('بودجه ۲۰ هزار تومان', turns, date).value, {
    minutes: 2,
    contacts: true,
    budget: 20000,
  });
});
test('calendar, tenant-specific cohorts, sparse data and delayed purchases', async () => {
  const db = client();
  await db.connect();
  try {
    for (const shop of ['arian', 'negarin'])
      await asClaims(db, ownerOf(seedUuid('seller:' + shop)), async () => {
        const out = await forecastForGoal(db, date);
        assert.ok(out.days >= 84);
        assert.ok(out.sales?.n >= 21);
        assert.ok(Array.isArray(await contextEvidence(db, date)));
      });
  } finally {
    await db.end();
  }
  const sample = [1, 2, 3].map((i) => ({
    channel: 'contacts',
    label: 'گروه',
    day: plusDays(date, -i - 7),
    attempts: 10,
    wins: 2,
    late: 1,
  }));
  const r = segmentEvidence(sample, date);
  assert.equal(r[0].late, 3);
  assert.equal(r[0].wins, 6);
  assert.equal(segmentEvidence(sample.slice(0, 1), date).length, 0);
});
test('a small gap does not prune the first viable dose after time and routine costs', () => {
  const p = { sales: { extra: 127740 }, profit: { extra: 11135 } };
  const s = { ...contact, attempts: 20, wins: 4, goods: 3066660, profit: 739040, routine: 1, available: 11 };
  const l = resources({
    minutes: 24,
    minuteValue: 2933,
    dailyCash: 13754,
    contactCost: 2539,
    contactMinutes: 3,
    minMargin: 5,
  });
  const chosen = planDay(p, [s], l);
  assert.deepEqual(
    [chosen.lines[0].count, chosen.used, chosen.spent, chosen.lines[0].safeProfit],
    [3, 9, 7617, 6754],
  );
  assert.equal(planDay(p, [s], { ...l, minutes: 8 }).lines.length, 0);
});
