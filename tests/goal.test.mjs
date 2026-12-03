// «هدف سود»: the verdict, the percentages and today's steps — pure, no database.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { goalSteps, goalVerdict, pct, proposalLine, TOOLS } from '../src/lib/goal.mjs';

const proposal = {
  baseline: 33000000, extra: 3000000, run_rate: 30000000, season_index: 1.1, season_basis: 'last_year', horizon_months: 1,
  levers: [
    { key: 'winback', monthly: 2000000, basis: 'measured', people: 28, per_person: 84518, treated: 31 },
    { key: 'calls', monthly: 400000, basis: 'assumed', people: 3, rate: 0.15, per_buyer: 830000 },
    { key: 'markdown', monthly: 0, once: 900000, basis: 'estimated', products: 2 },
    { key: 'price', monthly: 600000, basis: 'estimated', products: 4 },
    { key: 'till', monthly: 0, basis: 'none', share: 0, acceptance: 0, unit_profit: 0 },
    { key: 'carts', monthly: 0, basis: 'none', people: 0 },
  ],
  dead_stock: { products: 2, cash: 45500000 },
};

test('steps: every tool that adds profit, ranked (one-offs by their amount), tools without data left out, dead stock last', () => {
  const s = goalSteps(proposal, { callsToday: 3 });
  assert.deepEqual(s.map((x) => x.key), ['winback', 'markdown', 'price', 'calls', 'dead']);
  assert.match(s[0].why, /پیام نگرفتند/);
  assert.equal(s[1].once, 900000);
  assert.match(s.find((x) => x.key === 'calls').title, /۳ مشتری/);
  assert.equal(s.at(-1).monthly, 0);
  assert.match(s.at(-1).why, /نه سود/);
  for (const x of s) assert.ok(x.href.startsWith('/'));
  assert.deepEqual(goalSteps(proposal, { callsToday: 0 }).map((x) => x.key), ['winback', 'markdown', 'price', 'dead']);
  // every lever the database returns has a place in the app
  for (const k of ['calls', 'winback', 'till', 'price', 'replenish', 'inquiries', 'carts', 'acquisition', 'campaigns', 'markdown',
    'preorders', 'bundles', 'wholesale', 'leaks']) assert.ok(TOOLS[k], k);
});

test('0170: pre-orders, bundles and wholesale as steps, each saying where its number comes from', () => {
  const s = goalSteps({ levers: [
    { key: 'preorders', monthly: 0, once: 600000, basis: 'assumed', units: 5, people: 2, items: 1, rate: 0.5, margin: 0.4 },
    { key: 'bundles', monthly: 250000, basis: 'assumed', proposed: 2, live: 1, uplift_pp: 5 },
    { key: 'wholesale', monthly: 400000, basis: 'assumed', buyers: 3, orders: 11, hand_discount: 4800000, share: 0.12, tier_pct: 5, tiers_set: false, rate: 0.5 },
    { key: 'wholesale_none', monthly: 0, basis: 'none' },
  ] });
  // 0175: by profit per minute — bundles 250,000 / 2 min, pre-orders 600,000 / 5, wholesale 400,000 / 15
  assert.deepEqual(s.map((x) => x.key), ['bundles', 'preorders', 'wholesale']);
  const by = Object.fromEntries(s.map((x) => [x.key, x]));
  assert.match(by.preorders.why, /۵۰٪ رزروها/);
  assert.match(by.preorders.title, /۲ نفری که رزرو/);
  assert.match(by.bundles.why, /نصف سقف/);
  assert.match(by.bundles.title, /۲ بسته/);
  assert.match(by.wholesale.why, /پله اول پیشنهادی \(۵٪\)/);
  assert.match(by.wholesale.title, /قیمت عمده پله‌ای بگذارید/);
  assert.equal(by.preorders.href, '/preorders');
});

test('verdict: % reached against % of time gone, growth aimed and at the current pace; no projection in the first days', () => {
  const base = { goal: { target: 30000000, growth_pct: 15 }, days_left: 20, per_day_needed: 1000000, projection: 25000000,
    achieved_pct: 16.7, time_pct: 33, projected_pct: 83, growth_so_far_pct: -4.2, vs_last_year_pct: 12.5 };
  assert.equal(goalVerdict({ goal: null }), null);
  const behind = goalVerdict({ ...base, state: 'behind', profit_so_far: 5000000, pace: 10000000, days_elapsed: 10 });
  assert.equal(behind.tone, 'warn');
  assert.match(behind.headline, /۵ میلیون تومان عقب‌تر/);
  assert.equal(behind.pct, 17);
  assert.match(behind.percent, /۱۶٫۷٪ هدف رسیده و ۳۳٪ زمان/);
  assert.match(behind.growth, /۱۵٪.*منفی ۴٫۲٪/);
  assert.match(behind.yoy, /۱۲٫۵٪/);
  assert.equal(behind.projectedPct, 83);
  const ahead = goalVerdict({ ...base, state: 'ahead', profit_so_far: 12000000, pace: 10000000, days_elapsed: 3 });
  assert.equal(ahead.tone, 'good');
  assert.equal(ahead.projection, null, 'too early to project');
  assert.doesNotMatch(ahead.growth, /روند فعلی/);
  const done = goalVerdict({ ...base, state: 'reached', profit_so_far: 31000000, pace: 20000000, days_elapsed: 20 });
  assert.equal(done.pct, 100);
  assert.match(done.headline, /رسید/);
});

test('the proposal line says where the number comes from, season included', () => {
  assert.match(proposalLine(proposal), /یک ماه.*۳۳ میلیون تومان.*فصل پارسال بیشتر.*۳ میلیون تومان/);
  assert.match(proposalLine({ ...proposal, horizon_months: 3, season_basis: 'flat' }), /۳ ماه.*روند ۹۰ روز اخیر/);
  assert.match(proposalLine({ ...proposal, extra: 0 }), /هنوز به آن اضافه نشده/);
  // 0176: the potential beyond what is counted is said, and said not to count
  assert.match(proposalLine({ ...proposal, levers_total: 3000000, potential_total: 9000000 }), /تا ۶ میلیون تومان بیشتر ممکن است، ولی تا شاهدش جمع نشود در هدف حساب نمی‌شود/);
  assert.equal(pct(-3), 'منفی ۳٪');
});

test('0171: the leaks tool says what it counts and what it leaves to other tools', () => {
  const [s] = goalSteps({ levers: [{ key: 'leaks', monthly: 900000, basis: 'assumed', stale_products: 2, stale_amount: 1200000, below_cost: 1,
    discount_members: 1, discount_amount: 800000, discount_net: 600000, rate: 0.5 }] });
  assert.equal(s.href, '/leaks');
  assert.match(s.why, /۲ کالا با گران شدن خرید/);
  assert.match(s.why, /زیر قیمت خرید/);
  assert.match(s.why, /سهم مشتری‌های عمده/);
  assert.match(s.why, /دوباره شمرده نمی‌شوند/);
});

test('0171: the price tool says when competitors\' prices cap its steps', () => {
  const [a] = goalSteps({ levers: [{ key: 'price', monthly: 500000, basis: 'estimated', products: 4, with_competitors: 2 }] });
  assert.match(a.why, /برای ۲ کالا قیمت پیشنهادی از میانه قیمت رقبا بالاتر نمی‌رود/);
  const [b] = goalSteps({ levers: [{ key: 'price', monthly: 500000, basis: 'estimated', products: 4, with_competitors: 0 }] });
  assert.doesNotMatch(b.why, /رقبا/);
});

test('0173: the scorecard rows — kept or today\'s promise, a verdict by the result, tools with nothing left out', async () => {
  const { scorecardRows } = await import('../src/lib/goal.mjs');
  const rows = scorecardRows({ days: 30, tools: [
    { key: 'winback', promised: 300000, realized: 400000, basis: 'measured', uses: 3 },
    { key: 'calls', promised: 200000, realized: 50000, basis: 'observed', uses: 12 },
    { key: 'till', promised: null, realized: 90000, basis: 'observed', uses: 30 },
    { key: 'campaigns', promised: 100000, realized: null, basis: 'measured', uses: 5 },
    { key: 'preorders', promised: null, realized: null, basis: 'not_measured', uses: 2 },
    { key: 'carts', promised: null, realized: null, basis: 'measured', uses: 0 },
    { key: 'price', promised: 364000, realized: 0, basis: 'observed', uses: 0 },
  ] }, [{ key: 'till', monthly: 60000 }, { key: 'preorders', monthly: 0, once: 500000 }]);
  const by = Object.fromEntries(rows.map((r) => [r.key, r]));
  assert.equal(by.winback.verdict.text, 'به قولش رسید');
  assert.equal(by.calls.verdict.text, 'کمتر از نصف قولش');
  assert.deepEqual([by.till.promised, by.till.promisedToday, by.till.verdict.tone], [60000, true, 'good']);
  assert.match(by.campaigns.verdict.text, /نمونه کم/);
  assert.deepEqual([by.preorders.promised, by.preorders.verdict.text], [500000, 'هنوز سنجیده نمی‌شود']);
  assert.equal(by.carts, undefined, 'nothing to show');
  assert.deepEqual([by.price.verdict.text, by.price.verdict.tone], ['استفاده نشده', 'warn'], 'not tried: not a failure');
  assert.equal(rows[0].key, 'preorders', 'the biggest promise first');
});

test('0174: learned rates say so — pre-order pick-ups observed, buy-again reminders measured', async () => {
  const { goalSteps } = await import('../src/lib/goal.mjs');
  const s = goalSteps({ levers: [
    { key: 'preorders', monthly: 0, once: 700000, basis: 'observed', units: 4, items: 1, people: 1, rate: 0.6, margin: 0.4, judged: 20, picked_up: 12 },
    { key: 'replenish', monthly: 900000, basis: 'measured', people: 45, per_person: 20000, treated: 30, per_order: 300000 },
  ] });
  const by = Object.fromEntries(s.map((x) => [x.key, x]));
  assert.match(by.preorders.why, /۱۲ از ۲۰ نفر/);
  assert.doesNotMatch(by.preorders.why, /فرض محتاطانه/);
  assert.match(by.replenish.why, /۳۰ نفر/);
  assert.doesNotMatch(by.replenish.why, /فرض محتاطانه/);
});

test('0175: steps ranked by profit per minute of the owner\'s time; the day\'s minutes draw the line', async () => {
  const { goalSteps, fitDay } = await import('../src/lib/goal.mjs');
  const steps = goalSteps({ levers: [
    { key: 'calls', monthly: 1200000, basis: 'assumed', people: 30, rate: 0.15, per_buyer: 300000 },   // 5 calls today: 10 min
    { key: 'winback', monthly: 900000, basis: 'assumed', people: 40, rate: 0.1, per_order: 300000 },   // 2 min
    { key: 'price', monthly: 2000000, basis: 'estimated', products: 30 },                              // 20 products: 40 min
    { key: 'wholesale', monthly: 300000, basis: 'assumed', buyers: 2, tier_pct: 5, tiers_set: false }, // 15 min
  ], dead_stock: { products: 3, cash: 5000000 } }, { callsToday: 5 });
  assert.deepEqual(steps.map((x) => [x.key, x.minutes]), [['winback', 2], ['calls', 10], ['price', 40], ['wholesale', 15], ['dead', 0]]);
  assert.equal(steps[0].perMinute, 450000);
  assert.deepEqual(fitDay(steps, 15), { fits: ['winback', 'calls'], used: 12, budget: 15 }, 'price (40 min) does not fit; wholesale is not skipped over it only if it fits');
  assert.deepEqual(fitDay(steps, 30).fits, ['winback', 'calls', 'wholesale'], 'a later step that fits still fits');
  assert.deepEqual(fitDay(steps, null), { fits: ['winback', 'calls', 'price', 'wholesale'], used: 67, budget: null });
});

test('time-limited selection matches exhaustive feasible choices on a small portfolio', async () => {
  const { fitDay } = await import('../src/lib/goal.mjs');
  const steps = [[6,13],[5,10],[5,10]].map(([minutes,monthly],i) => ({key:String(i),minutes,monthly,once:0}));
  for (let budget=1;budget<=16;budget++) {
    let best=0;
    for (let mask=0;mask<2**steps.length;mask++) {
      const set=steps.filter((_,i)=>mask & (1<<i));
      if (set.reduce((s,x)=>s+x.minutes,0)<=budget) best=Math.max(best,set.reduce((s,x)=>s+x.monthly,0));
    }
    const plan=fitDay(steps,budget);
    assert.ok(plan.used<=budget);
    assert.equal(plan.fits.reduce((s,key)=>s+steps[Number(key)].monthly,0),best);
  }
  assert.deepEqual(fitDay(steps,10).fits,['1','2']);
});
