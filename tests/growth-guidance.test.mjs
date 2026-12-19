import { test } from 'node:test';
import assert from 'node:assert/strict';
import { TOOLS } from '../src/lib/goal.mjs';
import { tracks } from '../src/lib/coaching.mjs';
import {
  guidance,
  toolFocus,
  milestones,
  growthIntent,
  coachResponse,
  managerPractice,
  observed,
} from '../src/lib/growth-guidance.ts';
const day = '2026-12-18';
const journal = { history: [], profile: { minutes: 5 } };
function context(extra = {}, j = journal) {
  return guidance(
    { asOf: day, shortfall: 200 },
    {
      w: {
        week: { orders: 6, revenue: 120, net_profit: 12 },
        usual: { orders: 10, revenue: 200, net_profit: 40 },
      },
      proposal: { levers: [], history_days: 90, new_store: false },
      customers: { total: 0 },
      signals: { restock: 0, prices: 0, credit: 0, calls: 0, competitors: 0 },
      campaigns: { measured: 0, negative: 0 },
      ...extra,
    },
    j,
  );
}
test('all growth levers have a track, weak history and incomplete records take priority; a capped 90 is normal', () => {
  for (const key of Object.keys(TOOLS)) assert.ok(tracks[toolFocus[key]], key);
  assert.equal(context().plan.choice, 'orders');
  assert.equal(context({ proposal: { new_store: true, levers: [] } }).plan.choice, 'records');
  const costs = { source: 'books', expenses: 900, after: -100 };
  assert.equal(context({ costs }).plan.choice, 'margin');
  assert.equal(context({ costs, recording: { complete: false, silent_n: 3 } }).plan.choice, 'records');
  const proposal = { levers: [{ key: 'stockouts', monthly: 100, out_now: 2, basis: 'estimated', products: 2 }] };
  const g = context({ proposal });
  assert.equal(g.plan.choice, 'stock');
  assert.equal(g.steps[0].fits, false);
  assert.equal(g.steps[0].href, TOOLS.stockouts.href);
});
test('fresh customer segments, inventory, competitors, execution and failed campaign signals are distinct', () => {
  const customers = { date: day, total: 15, risk: 3, opportunity: 7 };
  const g = context({
    customers,
    signals: { restock: 2, competitors: 2 },
    campaigns: { negative: 1, measured: 2 },
  });
  assert.equal(g.findings[0].source, 'رفتار مشتریان');
  assert.equal(context({ customers: { ...customers, date: '2026-10-01' } }).findings[0].source, 'فروش هفتگی');
  for (const route of ['/forecast', '/competitors', '/goal/decisions'])
    assert.ok(g.findings.some((v) => v.href === route));
  assert.equal(context({ execution: { behind_days: 6, acted_days: 0 } }).plan.choice, 'orders');
});
test('rolling milestones remain cumulative and do not demand work after the deadline', () => {
  const a = { started: '2026-12-01', due: '2027-02-28', target: 90, done: 7 };
  assert.deepEqual(
    milestones(a, '2026-12-08').map((v) => v.left),
    [1, 7, 23, 83],
  );
  assert.deepEqual(
    milestones(a, '2027-03-01').map((v) => v.target),
    [90],
  );
  assert.equal(milestones(a, a.due).length, 1);
  assert.equal(observed({ basket: null }, 'basket'), null);
  assert.equal(observed({ goods: 123 }, 'goods'), 123);
  assert.equal(observed({ orders: 0 }, 'orders'), 0);
  assert.equal(observed({ profit: 1 }, 'profit'), null);
});
test('short coaching followups use journal experience without hijacking general questions or writing state', () => {
  const episode = {
    focus: 'orders',
    checks: [{ barrier: 'time' }],
    review: { decision: 'repeat', outcome: 'met', lesson: 'یک تماس قبل از ظهر' },
  };
  const j = { ...journal, history: [episode] };
  const g = context({}, j);
  const reply = coachResponse('برنامه رشد من چیست؟', j, g, day);
  assert.ok(growthIntent('وقت ندارم', [{ role: 'assistant', text: reply }]));
  assert.ok(!growthIntent('وقت ندارم', []));
  assert.ok(!growthIntent('چی بفروشم؟', [{ role: 'assistant', text: reply }]));
  assert.match(coachResponse('وقت ندارم', j, g, day), /یک تماس قبل از ظهر/);
  assert.equal(j.history.length, 1);
});
test('management habits require repeat evidence and ignore auto-close records', () => {
  const entry = {
    focus: 'stock',
    hypothesis: 'کسری',
    checks: [{}],
    review: { outcome: 'partial', reflection: 'بازنگری' },
  };
  const history = [entry, entry];
  assert.equal(managerPractice(history, 'stock').level, 3);
  assert.equal(managerPractice(history, 'orders').level, 0);
  assert.equal(
    managerPractice(
      history.map((e) => ({ ...e, checks: [{ automatic: true }] })),
      'stock',
    ).level,
    1,
  );
});

test('when sales are steady, ask about dormant inventory rather than an unrelated shortage', () => {
  const stable = { orders: 10, revenue: 200, net_profit: 40 };
  const g = context({
    proposal: { levers: [], dead_stock: { products: 4, cash: 500 } },
    w: { week: stable, usual: stable },
  });
  assert.equal(g.plan.choice, 'stock');
  assert.match(coachResponse('برنامه رشد من', journal, g, day), /این موجودی هنوز مشتری/);
  assert.equal(
    context({ w: { week: stable, usual: stable }, execution: { behind_days: 6, acted_days: 0 } }).plan.choice,
    'team',
  );
});
test('a repeat request without verified results cannot replace the current diagnosis', () => {
  const last = {
    focus: 'basket',
    action: 'فروش مکمل',
    unit: 'بار',
    checks: [],
    metric: 'goods',
    review: { decision: 'repeat', outcome: 'met' },
  };
  const recommendation = context({}, { ...journal, history: [last] });
  assert.equal(recommendation.plan.choice, 'orders');
  assert.equal(recommendation.reconsider, true);
  assert.equal(last.review.decision, 'repeat');
});
