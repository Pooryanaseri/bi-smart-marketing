// «هدف سود این ماه»: the verdict and today's steps — pure, no database.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { goalSteps, goalVerdict, proposalLine } from '../src/lib/goal.mjs';

const proposal = {
  baseline: 33000000, extra: 3000000,
  levers: [
    { key: 'winback', monthly: 2000000, basis: 'measured', people: 28, per_person: 84518, treated: 31 },
    { key: 'calls', monthly: 400000, basis: 'assumed', people: 3, rate: 0.15, per_buyer: 830000 },
    { key: 'till', monthly: 0, basis: 'none', share: 0, acceptance: 0, unit_profit: 0 },
  ],
  dead_stock: { products: 2, cash: 45500000 },
};

test('steps: ranked by monthly profit, levers that add nothing left out, dead stock last as cash', () => {
  const s = goalSteps(proposal, { callsToday: 3 });
  assert.deepEqual(s.map((x) => x.key), ['winback', 'calls', 'dead']);
  assert.match(s[0].why, /گروه کنترل/);
  assert.match(s[1].title, /۳ مشتری/);
  assert.match(s[1].why, /فرض محتاطانه/);
  assert.equal(s[2].monthly, 0);
  assert.match(s[2].why, /نه سود/);
  // no one to call today: no call step
  assert.deepEqual(goalSteps(proposal, { callsToday: 0 }).map((x) => x.key), ['winback', 'dead']);
});

test('verdict: none without a goal; behind, ahead, reached; no projection in the first days', () => {
  const base = { goal: { target: 30000000 }, days_left: 20, per_day_needed: 1000000, projection: 25000000 };
  assert.equal(goalVerdict({ goal: null }), null);
  const behind = goalVerdict({ ...base, state: 'behind', profit_so_far: 5000000, pace: 10000000, days_elapsed: 10 });
  assert.equal(behind.tone, 'warn');
  assert.match(behind.headline, /۵ میلیون تومان عقب‌تر/);
  assert.equal(behind.pct, 17);
  assert.equal(behind.projection, 25000000);
  const ahead = goalVerdict({ ...base, state: 'ahead', profit_so_far: 12000000, pace: 10000000, days_elapsed: 3 });
  assert.equal(ahead.tone, 'good');
  assert.equal(ahead.projection, null, 'too early to project');
  const done = goalVerdict({ ...base, state: 'reached', profit_so_far: 31000000, pace: 20000000, days_elapsed: 20 });
  assert.equal(done.pct, 100);
  assert.match(done.headline, /رسید/);
});

test('the proposal line says where the number comes from', () => {
  assert.match(proposalLine(proposal), /۳۳ میلیون تومان.*۳ میلیون تومان/);
  assert.doesNotMatch(proposalLine({ ...proposal, extra: 0 }), /اضافه/);
});
