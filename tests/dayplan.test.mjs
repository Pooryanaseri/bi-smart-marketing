// «برنامه امروز»: the plan builder — pure.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { buildDayPlan } from '../src/lib/dayplan.mjs';

test('items ranked by profit; only no-money actions in the one tap; coverage of today\'s need', () => {
  const p = buildDayPlan({
    needed: 2_000_000, source: 'goal', review: 2,
    suggestions: [{ id: 's1', title: 'پیام بازگشت · مریم', expected: 150000 }, { id: 's2', title: 'بی‌سود', expected: -5 }],
    winback: { expected: 900000, people: 20 }, calls: { count: 5, expected: 600000 }, till: { expected: 15000, with: 'مانتو', product: 'شال' },
  });
  assert.deepEqual(p.items.map((i) => i.kind), ['winback', 'calls', 'suggestion', 'till']);
  assert.equal(p.expected, 900000 + 600000 + 150000 + 15000);
  assert.equal(p.bulkCount, 2, 'the win-back campaign and the suggestion; calls and the till are by hand');
  assert.ok(!p.items.some((i) => i.id === 's2'), 'nothing that does not pay');
  assert.equal(Math.round(p.coverage * 100), 83);
  assert.match(p.headline, /برای ماندن روی هدف امروز ۲ میلیون تومان سود لازم است؛ این برنامه حدود ۱٫۷ میلیون تومان می‌آورد \(۸۳٪ آن\)/);
  assert.equal(p.review, 2);
});

test('without a goal it compares with a normal day; nothing ready says so', () => {
  assert.match(buildDayPlan({ needed: 1_000_000, source: 'normal', calls: { count: 2, expected: 100000 } }).headline, /برای یک روز معمول/);
  assert.equal(buildDayPlan({ needed: 1_000_000, source: 'goal' }).headline, 'امروز کار آماده‌ای برای سود بیشتر نیست.');
  assert.equal(buildDayPlan({ needed: null, source: 'normal', calls: { count: 1, expected: 50000 } }).coverage, null);
});
