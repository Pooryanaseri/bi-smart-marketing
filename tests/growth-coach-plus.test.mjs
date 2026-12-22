import test from 'node:test';
import assert from 'node:assert/strict';
import { capacity, strategy, launch, residual, firstStep } from '../src/lib/growth-strategy.ts';
import { initiatives } from '../src/lib/growth-board.ts';
import { plusDays } from '../src/lib/coaching.mjs';
import { scenario, parseLimits } from '../src/lib/growth-dialog.ts';
import { growthIntent } from '../src/lib/growth-guidance.ts';
import { sessionPrompt } from '../src/lib/growth-review.ts';
const date = '2026-12-22';
test('Persian limits interrupt conflicting plans and never silently allow restricted calls', () => {
  assert.equal(parseLimits('فقط یک ربع وقت دارم').value.minutes, 15);
  assert.equal(parseLimits('امروز تماس تلفنی نمی‌تونم بگیرم').value.contacts, true);
  for (const m of [
    '۳۰ دقیقه وقت داشتم ولی الان اصلاً وقت ندارم',
    'تماس فقط با مشتری‌های قبلی مجازه',
    'یک ربع یا ۲۰ دقیقه',
    'فردا یک ربع وقت دارم',
  ]) {
    const x = parseLimits(m);
    assert.ok(x.question, m);
    assert.deepEqual(x.value, {});
  }
  assert.equal(parseLimits('امروز نیم ساعت وقت دارم و تماس نمی‌گیرم').value.minutes, 30);
  assert.equal(growthIntent('فقط یک ربع وقت دارم', []), true);
  assert.equal(growthIntent('آیا هدف فروش شدنی است؟', []), true);
  assert.equal(
    scenario('بله', [{ role: 'assistant', text: 'مربی رشد · اجازه تماس مشروط است' }], date).value.contacts,
    true,
  );
  assert.deepEqual(scenario('بله', [], date).value, {});
});
const days = Array.from({ length: 91 }, (_, i) => ({
  date: plusDays(date, -i - 1),
  orders: 2,
  sales: Math.floor(i / 7) % 2 ? 100 : 50,
  profit: Math.floor(i / 7) % 2 ? 10 : 30,
  valid: true,
}));
const p = {
  date,
  days: 14,
  sales: { remaining: 1120 },
  profit: { remaining: 350 },
  forecast: { capacity: capacity(days, date, true) },
};
test('joint goal conflict is detected from full historical weeks only', () => {
  const s = strategy(p, date, '');
  assert.ok(s.conflict);
  assert.equal(s.joint, 0);
  assert.equal(s.n, 13);
  assert.equal(strategy({ ...p, profit: null }, date, '').joint, 6);
  assert.equal(strategy({ ...p, days: 6 }, date, ''), null);
  assert.equal(strategy(p, date, 'missing records'), null);
  assert.equal(strategy({ ...p, uncertain: true }, date, ''), null);
  assert.equal(strategy(p, plusDays(date, 1), ''), null);
  assert.equal(capacity(days, date, false), null);
  assert.equal(capacity(days.slice(0, 55), date, true), null);
  assert.equal(
    capacity([...days, { date, sales: 1e9, profit: 1e9, orders: 1, valid: true }], date, true).length,
    13,
  );
});
test('all board domains have a daily first step without duplicating weekly returns', () => {
  for (const k of [...Object.keys(initiatives), 'sms', 'buy', 'daily']) assert.ok(firstStep[k]);
  const best = {
    rows: [
      { key: 'price', minutes: 8, safe: 16 },
      { key: 'supply', minutes: 3, safe: 9 },
    ],
    sales: 400,
    safe: 25,
    capital: 40,
    cash: 20,
  };
  const policy = { gap: 300, profitGap: 32, capital: 50, cash: 25 };
  assert.equal(launch(best)[0].key, 'supply');
  assert.equal(best.rows[0].key, 'price');
  assert.deepEqual(residual({ best, policy }), { sales: 0, profit: 7, capital: 10, cash: 5 });
  assert.equal(residual({ best, policy, reason: 'locked' }), null);
});
test('clarity and motivation get different exercises after a setback', () => {
  assert.match(sessionPrompt(['clarity'], 'clarity', 5), /نمونه/);
  assert.match(sessionPrompt([], 'motivation', 5, 'blocked'), /جایگزین/);
});
import { pilotHistory } from '../src/lib/growth-pilot.ts';
test('only two comparable recent separate losses can pause the same pilot', () => {
  const item = { title: 'قیمت یک قلم', key: 'price' };
  function trial(offset) {
    const started = plusDays(date, offset);
    const part = {
      ...item,
      checked: 35,
      randomized: true,
      complete: true,
      data: { before: 400, after: 310, prior: 400, control: 400, cash: 10, minutes: 0 },
      minimum: 50,
      net: -100,
      interval: [-150, -50],
    };
    return {
      started,
      due: plusDays(started, 6),
      closed: plusDays(started, 7),
      done: 1,
      target: 1,
      portfolio: { rows: [item] },
      review: { extraCost: 10, actualMinutes: 0, components: [part] },
    };
  }
  const before = trial(-18),
    last = trial(-8);
  const refused = (b) => pilotHistory({ history: [before, b] }, date).refusal(item);
  assert.ok(refused(last));
  assert.equal(refused(trial(-15)), '');
  assert.equal(refused({ ...last, closed: last.due }), '');
  assert.equal(refused({ ...last, review: { ...last.review, extraCost: 30 } }), '');
  assert.equal(refused({ ...last, review: { ...last.review, disrupted: 'تعطیلی' } }), '');
  assert.equal(
    pilotHistory({ history: [before, last] }, date).refusal({ ...item, title: 'قیمت کالای دیگر' }),
    '',
  );
  last.review.components[0].checked = 29;
  assert.equal(refused(last), '');
});
