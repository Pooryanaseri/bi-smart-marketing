import { test } from 'node:test';
import assert from 'node:assert/strict';
import { diagnose, coachingPlan, nextStep, readFields, plusDays } from '../src/lib/coaching.mjs';

test('distinguish basket, volume, margin and missing sales without crediting an intervention', () => {
  const usual = { orders: 10, revenue: 200, net_profit: 40 };
  const explain = (week) => diagnose({ week, usual }).key;
  assert.equal(explain({ orders: 0 }), 'records');
  assert.equal(explain({ orders: 10, revenue: 120 }), 'basket');
  assert.equal(explain({ orders: 6, revenue: 120 }), 'orders');
  assert.equal(explain({ orders: 11, revenue: 220, net_profit: 10 }), 'margin');
  assert.equal(diagnose({ week: { orders: 6, revenue: 120 }, usual }, 3).key, 'stock');
});
test('recent barriers constrain the next experiment, stopped work is not repeated', () => {
  const prev = { focus: 'basket', review: { decision: 'stop' }, checks: [{ barrier: 'time' }] };
  const plan = coachingPlan({ key: 'basket' }, { minutes: 35 }, [prev, prev]);
  assert.equal(plan.choice, 'orders');
  assert.equal(plan.limit, 1);
  assert.equal(plan.repeated, 'time');
  assert.equal(
    coachingPlan({ key: 'records' }, {}, [{ ...prev, review: { decision: 'repeat' } }]).choice,
    'records',
  );
});
test('daily pace, crossed deadline, completion, Unicode input, bounded choices', () => {
  const a = { checks: [], action: 'تمرین', unit: 'بار', target: 10, done: 5, due: '2027-01-02' };
  assert.equal(plusDays('2026-12-31', 2), a.due);
  assert.match(nextStep(a, '2027-01-01'), /۳ بار/);
  assert.match(nextStep(a, '2027-01-03'), /گذشته/);
  assert.match(nextStep({ ...a, done: 10 }, '2027-01-03'), /انجام شد/);
  const form = new FormData();
  form.set('n', '۱٢');
  form.set('op', 'constructor');
  assert.equal(readFields(form).integer('n', 0, 20), 12);
  assert.throws(() => readFields(form).integer('n', 0, 10));
  assert.throws(() => readFields(form).key('op', { start: 1 }));
});
test('a same-day check does not demand another daily quota and a repeated obstacle prompts reflection', async () => {
  const { reflection } = await import('../src/lib/coaching.mjs');
  const a = {
    started: '2026-12-01',
    due: '2026-12-30',
    done: 2,
    target: 12,
    unit: 'تماس',
    checks: [
      { day: '2026-12-09', barrier: 'time' },
      { day: '2026-12-07', barrier: 'time' },
    ],
  };
  assert.match(reflection(a, '2026-12-09'), /چند روز/);
  assert.doesNotMatch(nextStep(a, '2026-12-09'), /پیشنهاد امروز/);
  assert.match(nextStep(a, '2026-12-17'), /هفتگی/);
});
