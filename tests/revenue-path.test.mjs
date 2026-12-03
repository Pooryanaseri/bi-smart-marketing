import { test } from 'node:test';
import assert from 'node:assert/strict';
import { revenuePath } from '../src/lib/revenue-path.mjs';

test('daily schedule and period remaining use distinct denominators', () => {
  const x = revenuePath({ actual: 280e6, target: 500e6 }, 16, 25);
  assert.deepEqual(x, { scheduled: 320e6, shortfall: 40e6, remaining: 220e6, percent: 56, dailyFromToday: 22e6 });
});
test('last day, exceeded target and missing goal', () => {
  assert.equal(revenuePath({actual: 99, target: 100}, 30, 30).dailyFromToday, 1);
  assert.equal(revenuePath({actual: 101, target: 100}, 30, 30).remaining, 0);
  assert.equal(revenuePath({actual: 101, target: null}, 30, 30), null);
  assert.equal(revenuePath({actual: 99, target: 100}, 31, 30), null);
});
