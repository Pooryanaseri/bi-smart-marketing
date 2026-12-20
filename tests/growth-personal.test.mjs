import { test } from 'node:test';
import assert from 'node:assert/strict';
import { planDay, dailyPace, resources, stamp } from '../src/lib/growth-target.ts';
const today = '2026-12-12';
const p = dailyPace(
  {
    as_of: today,
    month_start: '2026-09-23',
    month_end: '2026-12-21',
    horizon: 3,
    days_total: 90,
    days_elapsed: 81,
    profit_so_far: 200e6,
    revenue: { target: 1710e6, actual: 1200e6 },
    goal: { target: 303e6 },
  },
  {
    today: 0,
    todayProfit: 0,
    activeDays: 14,
    orders: 140,
    recent: 350e6,
    prior: 280e6,
    recentProfit: 70e6,
    priorProfit: 63e6,
    costsKnown: true,
  },
);
const s = {
  key: 'contacts',
  attempts: 50,
  wins: 10,
  goods: 50e6,
  profit: 2.5e6,
  today: 0,
  routine: 0,
  available: 5,
};
const a = { ...s, key: 'addons', goods: 24.75e6, profit: 7.5e6, available: 10 };
const plan = (settings = {}, signals = [s, a], pace = p) =>
  planDay(pace, signals, resources({ minutes: 2, ...settings }));
test('a bounded revenue trade-off closes the profit gap and explains the strict alternative', () => {
  const d = plan(),
    strict = plan({ flex: 0 });
  assert.deepEqual([d.lines[0].key, d.residual, d.profitResidual, d.used], ['addons', 10000, 0, 2]);
  assert.deepEqual([strict.lines[0].key, strict.residual, strict.profitResidual], ['contacts', 0, 250000]);
  assert.deepEqual([d.trade.sales, d.trade.profit], [10000, 250000]);
  assert.equal(plan({ flex: 1 }, [a, s]).lines[0].key, 'addons');
  assert.equal(plan({}, [s, { ...a, goods: 24e6 }]).lines[0].key, 'contacts');
  assert.equal(plan({}, [s, a], { ...p, profit: null }).lines[0].key, 'contacts');
  assert.equal(plan({ addonCost: 1 }).lines[0].key, 'contacts');
  assert.notEqual(stamp(d, d.lines[0]), stamp(plan({ flex: 1 }), d.lines[0]));
});
import { remember, interpret, memoryOf } from '../src/lib/growth-memory.ts';
import {
  parseLimits,
  constraints,
  combine,
  scenario,
  draftLink,
  personalPrompt,
} from '../src/lib/growth-dialog.ts';
import { coachResponse, growthIntent } from '../src/lib/growth-guidance.ts';
import { cleanMessage } from '../src/lib/assistant.mjs';

const dayPlan = (due, changes = {}) => ({
  counter: 'contacts',
  due,
  closed: today,
  checks: [],
  assignment: { key: 'contacts', count: 2, cost: 500 },
  bundle: [
    { key: 'contacts', count: 2, cost: 500 },
    { key: 'addons', count: 1, cost: 0 },
  ],
  review: {
    decision: 'repeat',
    outcome: 'miss',
    lesson: 'زمان تماس را تغییر دهم',
    finalDay: { hold: true, costsKnown: true },
    linked: [
      { key: 'contacts', n: 2, wins: 1, profit: 10000, sales: 1e6 },
      { key: 'addons', n: 1, wins: 0, profit: 0, sales: 0 },
    ],
    ...changes,
  },
});
const d1 = dayPlan('2026-12-10'),
  d2 = dayPlan('2026-12-11');
test('missed store quota does not veto a successful channel; repeated nonresponse limits only its own channel', () => {
  const mem = memoryOf({ profile: {}, history: [d2, d1] });
  const result = interpret(mem, today);
  assert.deepEqual(result.blocked, []);
  assert.deepEqual(result.preferred, ['contacts']);
  assert.deepEqual(result.caps, { addons: 1 });
  assert.equal(planDay(p, [a], { ...resources({ minutes: 8 }), ...result }).lines[0].count, 1);
  assert.equal(remember(mem, d2).contacts.rounds.length, 2);
  assert.deepEqual(interpret(mem, '2027-04-04').caps, {});
  assert.deepEqual(memoryOf({ profile: { memory: {} }, history: [d1] }), {});
  assert.deepEqual(memoryOf({ profile: {}, history: [] }), {});
});
test('manual stop and paired loss persist beyond recent history, reset cannot revive old entries', () => {
  const stop = dayPlan(d1.due, { decision: 'stop' });
  const m = remember({}, stop);
  assert.deepEqual(interpret(remember(m, d2), '2027-04-04').blocked, ['contacts', 'addons']);
  const loss = dayPlan(d1.due, { impact: { kind: 'paired', status: 'loss' } });
  delete loss.bundle;
  assert.deepEqual(interpret(remember({}, loss), today).blocked, ['contacts']);
  assert.deepEqual(
    interpret(memoryOf({ profile: { memory: { addons: m.addons } }, history: [stop] }), today).blocked,
    ['addons'],
  );
});
test('incomplete, uncosted, disrupted and trial days do not train financial preferences', () => {
  for (const r of [
    { finalDay: undefined },
    { finalDay: { costsKnown: false } },
    { disrupted: 'تعطیل' },
    { extraCost: 50 },
    { campaign: { status: 'pending' } },
  ]) {
    const m = remember({}, dayPlan(d1.due, r));
    assert.equal(m.contacts.rounds.length, 0);
  }
  const trial = dayPlan(d1.due);
  trial.bundle[0].trial = true;
  assert.equal(remember({}, trial).contacts.rounds.length, 0);
  const limited = [d1.due, d2.due].map((due) => ({
    ...dayPlan(due, { linked: [{ key: 'contacts', n: 0, wins: 0, profit: 0 }] }),
    checks: [{ barrier: 'time' }],
  }));
  assert.equal(interpret(limited.reduce(remember, {}), today).caps.contacts, 1);
});
test('tie-breaker respects economics first and only uses recent store experience for equal options', () => {
  const limits = { ...resources({ minutes: 2, addonMinutes: 2 }), preferred: ['addons'] };
  const same = { ...s, key: 'addons' };
  assert.equal(planDay(p, [s, same], limits).lines[0].key, 'addons');
  assert.equal(planDay(p, [s, { ...same, goods: 35e6 }], limits).lines[0].key, 'contacts');
});
test('clear numbers, currency, no-contact and no-stock rules; unclear amounts require clarification', () => {
  assert.deepEqual(parseLimits('امروز فقط ٢ دقیقه، بودجه ۱۲۰٬۰۰۰ ریال و امکان تماس ندارم').value, {
    minutes: 2,
    budget: 12000,
    contacts: true,
  });
  assert.equal(parseLimits('نیم ساعت وقت دارم').value.minutes, 30);
  assert.equal(parseLimits('بودجه ۵ هزار تومن').value.budget, 5000);
  assert.equal(parseLimits('امروز موجودی ندارم').value.addons, true);
  for (const q of [
    '۵ تا ۱۰ دقیقه',
    'فردا ۲ دقیقه',
    '۲.۵ دقیقه',
    'بودجه ۵۰۰۰۰',
    'هر تماس ۲ دقیقه',
    '۱۵۰۰ دقیقه',
    '۲ دقیقه یا ۵ دقیقه',
    'بودجه ۲۰ تومان یا ۴۰ تومان',
    'یازده دقیقه',
    'بودجه ۲ میلیون و ۳۰۰ هزار تومان',
  ])
    assert.ok(parseLimits(q).question, q);
  assert.equal(parseLimits('دو ساعت و بودجه ۵ هزار تومان').value.minutes, 120);
});
test('daily limits expire; chat cannot raise saved limits or revive blocked channels', () => {
  const noteLimits = { value: { contacts: true, minutes: 9 } },
    todayLimits = { date: today, value: { budget: 0, minutes: 3 } };
  const profile = { minutes: 7, dailyCash: 2000, noteLimits, todayLimits };
  assert.deepEqual(constraints(profile, '2026-12-13'), noteLimits.value);
  const r = resources(profile, combine(constraints(profile, today), { budget: 5000, minutes: 20 }));
  assert.deepEqual([r.budget, r.minutes, r.unavailable], [0, 3, ['contacts']]);
  assert.equal(planDay(p, [s, a], r, '', '', ['addons']).lines.length, 0);
  assert.deepEqual(constraints({ noteLimits: todayLimits }, '2026-12-13'), {});
});
const j = {
  profile: { sector: 'jewelry', team: 2, vision: 'رشد فروش', skills: { orders: 1 } },
  history: [],
  active: null,
};
const ctx = {
  day: plan({ minutes: 15 }, [s], { ...p, sales: { ...p.sales, extra: 5e6 } }),
  plan: { choice: 'orders' },
  options: [s],
};
const answer = (message, history = [], g = ctx) => coachResponse(message, j, g, today, history);
test('Persian coaching dialogue recomputes feasible dose, carries today’s limits and never writes a plan', () => {
  const initial = JSON.stringify([ctx, j]);
  const two = answer('مربی رشد، وقت ندارم فقط ۲ دقیقه می‌تونم وقت بذارم');
  const ten = answer('مربی رشد، وقت ندارم امروز ۱۰ دقیقه وقت دارم');
  assert.match(two, /۱ ارتباط در ۲ دقیقه/);
  assert.match(ten, /۵ ارتباط در ۱۰ دقیقه/);
  assert.match(ten, /همکار/);
  assert.match(two, /وزن/);
  const history = [{ role: 'assistant', text: cleanMessage(two, 2000) }];
  assert.ok(growthIntent('امکان تماس ندارم', history));
  const next = answer('امکان تماس ندارم', history);
  assert.match(next, /۲ دقیقه، بدون تماس/);
  assert.doesNotMatch(next, /۱ ارتباط در ۲ دقیقه/);
  assert.deepEqual(scenario('امکان تماس ندارم', history, '2026-12-13').value, { contacts: true });
  assert.match(answer('مربی رشد ۰ دقیقه وقت دارم'), /کاری اضافه نمی‌کنیم/);
  assert.match(
    answer('مربی رشد ۲ دقیقه', [], { ...ctx, day: { ...ctx.day, guard: 'تقویم مقایسه' } }),
    /تقویم مقایسه/,
  );
  assert.match(answer('مربی رشد ۲ دقیقه', [], { ...ctx, day: null }), /هدف درآمد/);
  assert.equal(JSON.stringify([ctx, j]), initial);
  assert.match(
    draftLink({ minutes: 2, budget: 0 }, today, 5),
    /#today-limits\?day=2026-12-12&rev=5&minutes=2&budget=0/,
  );
  assert.doesNotMatch(personalPrompt({ ...j.profile, team: 1 }, 'orders'), /همکار/);
});
