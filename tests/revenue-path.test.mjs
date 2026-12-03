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

test('changing the target changes the recommended follow-up without counting prospective sales', async () => {
  const { revenueFollowUp } = await import('../src/lib/goal.mjs');
  const actual = 280e6;
  const levers = [
    {key:'inquiries', people:9, basis:'assumed', monthly:1000, rate:0.99},
    {key:'carts', people:4, basis:'observed', monthly:100, avg_cart:25, rate:0.2},
  ];
  assert.equal(revenueFollowUp(revenuePath({actual,target:500e6},16,25), levers).href, '/carts');
  assert.equal(revenueFollowUp(revenuePath({actual,target:400e6},16,25), levers), null);
  assert.equal(revenueFollowUp({shortfall:1}, levers.slice(0,1)), null);
  assert.equal(revenueFollowUp(null, levers), null);
});

test('two weekly pace scenarios use merchandise sales and never count the analysis day twice', async () => {
  const { revenueScenarios } = await import('../src/lib/revenue-path.mjs');
  const r = {actual:280e6,target:500e6,recent_week:70e6,preceding_week:56e6};
  assert.deepEqual(revenueScenarios(r,16,30),{recent:{end:420e6,gap:80e6},preceding:{end:392e6,gap:108e6}});
  for (const [input, elapsed] of [[r,14],[r,30],[{...r,recent_week:null},16],[{...r,target:null},16]]) {
    assert.equal(revenueScenarios(input,elapsed,30),null);
  }
});
