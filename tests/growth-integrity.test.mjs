import { registerHooks } from 'node:module';
import { planDay, resources, dailyPace } from '../src/lib/growth-target.ts';
import { parseLimits } from '../src/lib/growth-dialog.ts';
import { practiceEvidence, skillProgress } from '../src/lib/growth-cycle.ts';
import { outlook } from '../src/lib/growth-forecast.ts';
import { plusDays } from '../src/lib/coaching.mjs';
const date = '2026-12-20';
const hooks = registerHooks({
  resolve(s, ctx, next) {
    if (s === '@/lib/coaching.mjs') return next('../../lib/coaching.mjs', ctx);
    if (s.startsWith('@/'))
      return {
        url:
          'data:text/javascript,' +
          encodeURIComponent(
            "export const businessToday=()=>'2026-12-20',getDecisionInputs=async()=>({messagingEnabled:false}),choosePortfolio=()=>({}),getGoalRestock=()=>({})",
          ),
        shortCircuit: true,
      };
    return next(s, ctx);
  },
});
const { actionBoard } = await import('../src/modules/coaching/board.ts');
hooks.deregister();
const fore = { sales: { week: 2100000, point: 300000, weak: false } };
const pace = (today, opening = 3000000, days = 10, forecast = fore) =>
  dailyPace(
    {
      days_total: 30,
      days_elapsed: 31 - days,
      as_of: date,
      month_start: '2026-12-01',
      month_end: '2026-12-30',
      revenue: { target: 9000000, actual: 9000000 - opening + today },
    },
    { today, recent: 2100000, prior: 2100000, orders: 7, todayProfit: 0 },
    forecast,
  );
const channel = {
  key: 'contacts',
  attempts: 100,
  wins: 50,
  goods: 10000000,
  profit: 2000000,
  routine: 0,
  today: 0,
  available: 1,
};
const manual = {
  title: 'آزمون قیمت',
  minutes: 10,
  cash: 10000,
  capital: 0,
  sales: 100000,
  gross: 30000,
  down: 25000,
  separate: false,
};
const journal = { history: [], profile: { scenarios: { date, items: { price: manual } } } };
const board = async (d, j = journal) => actionBoard({}, j, d, []);

import test from 'node:test';
import assert from 'node:assert/strict';
import { reviewAdvice, assessmentBasis } from '../src/lib/growth-review.ts';
const series = (drop = 0) =>
  Array.from({ length: 147 }, (_, i) => {
    const hit = i < 140 - drop;
    return {
      date: plusDays(date, i - 140),
      sales: hit ? 300000 : 0,
      profit: hit ? 50000 : 0,
      orders: hit ? 3 : 0,
      holiday: false,
      valid: true,
    };
  });
test('today is counted once across the day, week and remaining cycle', async () => {
  const forecast = outlook(series(), date);
  for (let days = 7; days <= 30; days++)
    for (let today of [0, 100000, 200000, 300000, 600000]) {
      const p = pace(today, 300000 * days, days, forecast);
      p.end = plusDays(date, days - 1);
      const b = await board(planDay(p, [], resources({ dailyCash: 10000 })));
      assert.equal(p.sales.gap, 0);
      assert.equal(b.policy.gap, 0);
      assert.equal(b.best.rows.length, 0);
    }
});
test('a later closure creates real weekly need but cannot restore consumed resources', async () => {
  const rows = series();
  rows[141].holiday = true;
  const p = pace(0, 3000000, 10, outlook(rows, date));
  const b = await board(
    planDay(
      p,
      [{ ...channel, today: 5 }],
      resources({ minutes: 10, contactMinutes: 2, contactCost: 2000, dailyCash: 10000 }),
    ),
  );
  assert.deepEqual([b.policy.gap, b.policy.cash, b.policy.minutes, b.best.rows.length], [300000, 0, 0, 0]);
});
test('same margin floor and residual after time at both horizons', async () => {
  const p = pace(0, 4000000);
  p.profit = { extra: 20000 };
  const d = planDay(
    p,
    [channel],
    resources({ minMargin: 15, contactMinutes: 10, minuteValue: 1000, minutes: 10 }),
  );
  assert.equal(d.lines.length, 0);
  const d2 = planDay(
    p,
    [channel],
    resources({ minMargin: 10, contactMinutes: 10, minuteValue: 1000, minutes: 10 }),
  );
  assert.equal(d2.profitResidual, 10000);
});
test('review compares realized economic gain, not invoice gain', () => {
  const initial = { asOf: plusDays(date, -1), reliable: true, amount: 2100000, profit: 400000 };
  const end = { asOf: plusDays(date, 6), reliable: true, amount: 2200000, profit: 415000 };
  const p = assessmentBasis({
    started: date,
    due: end.asOf,
    initial,
    metric: 'goods',
    threshold: 2200000,
    target: 1,
    done: 1,
    minuteValue: 1000,
  });
  const r = { outcome: 'met', observation: end, extraCost: 10000 };
  assert.equal(reviewAdvice(p, { ...r, actualMinutes: 10 }).change, -5000);
  assert.equal(reviewAdvice(p, { ...r, actualMinutes: 10 }).kind, 'loss');
  assert.notEqual(reviewAdvice(p, r).kind, 'promising');
});
test('mixed, spoken and negated ceilings', () => {
  assert.equal(parseLimits('بودجه‌ام فقط پانصد هزار تومنه').value.budget, 500000);
  assert.equal(parseLimits('بودجه‌ام یک میلیون و ۵۰۰ هزار تومان است').value.budget, 1500000);
  for (const msg of [
    'بودجه ۵۰۰ هزار تومان ندارم',
    'بودجه‌ام دو یا سه میلیون تومان است',
    'بودجه ۲ میلیون تومان نیست',
  ]) {
    const r = parseLimits(msg);
    assert.ok(r.question);
    assert.equal(r.value.budget, undefined);
  }
});
test('identical evidence across windows cannot imply improvement', () => {
  const cases = Array.from({ length: 6 }, (_, i) => {
    const due = plusDays(date, -7 * i - 1);
    return {
      started: plusDays(due, -6),
      due,
      closed: plusDays(due, 1),
      practice: { key: 'time' },
      review: {
        practiceResult: 'applied',
        practiceProof: [
          'امروز پیگیری کردم و نتیجه ثبت شد',
          'امروز تماس را قبل از ظهر انجام دادم',
          'قرار بعدی را در دفتر ثبت کردم',
        ][i % 3],
      },
      checks: [{ done: 1, day: due }],
      done: 1,
      target: 1,
    };
  });
  assert.ok(cases.every(practiceEvidence));
  assert.equal(skillProgress(cases).change, null);
});
test('unexpected sales halt suppresses weekly guidance and both paid paths', () => {
  const f = outlook(series(7), date);
  assert.ok(f.weekly.weak);
  assert.ok(f.weekly.interruption);
  assert.equal(f.weekly.profit, undefined);
  assert.ok(f.sales.weak);
});
import { componentReview } from '../src/lib/growth-components.ts';
import { patterns, managerCycle } from '../src/lib/growth-cycle.ts';
import { investigate } from '../src/lib/growth-causes.ts';
import { evaluate, schedulePairs } from '../src/lib/growth-impact.ts';
import { interpret } from '../src/lib/growth-memory.ts';
import { growthIntent } from '../src/lib/growth-guidance.ts';
test('profit-only weekly gap does not rise with profit booked today', async () => {
  for (const today of [0, 5000, 30000, 50000, 90000]) {
    const p = pace(0);
    p.todayProfit = today;
    p.profit = { remaining: 500000 - today, extra: 0 };
    p.forecast = { ...fore, profit: { point: 50000, week: 350000, weak: false } };
    assert.equal((await board(planDay(p, [], resources({})))).policy.profitGap, 0);
  }
});
test('mixed portfolio retains separate estimates, refusals and unknowns', async () => {
  const p = {
    minuteValue: 1000,
    portfolio: {
      rows: [
        { key: 'price', title: 'اصلاح قیمت' },
        { key: 'basket', title: 'سبد' },
      ],
    },
    due: plusDays(date, -1),
  };
  const data = new FormData();
  data.set('decision', 'repeat');
  data.set('decision_price', 'stop');
  for (const [k, v] of Object.entries({
    done: 'yes',
    confirm: 'yes',
    proof: 'دو گروه ده نفره در دو شعبه',
    before: 100000,
    after: 130000,
    prior: 80000,
    control: 92000,
    cash: 10000,
    minutes: 10,
  }))
    data.set('part_price_' + k, String(v));
  const parts = componentReview(p, data, date);
  assert.equal(parts[0].net, -2000);
  assert.equal(parts[1].net, undefined);
  assert.equal(parts[1].complete, false);
  assert.throws(() => componentReview(p, data, p.due));
  data.set('part_basket_confirm', 'yes');
  assert.throws(() => componentReview(p, data, date));
  data.delete('part_basket_confirm');
  data.set('disrupted', 'تعطیلی');
  assert.throws(() => componentReview(p, data, date));
  const j = {
    history: [{ ...p, closed: date, review: { decision: 'repeat', components: parts } }],
    profile: { scenarios: { date, items: { price: manual, basket: manual } } },
  };
  const b = await board(planDay(pace(0, 4000000), [], resources({ dailyCash: 10000 })), j);
  assert.deepEqual(
    b.best.rows.map((s) => s.key),
    ['basket'],
  );
});
test('six weeks reveal a prior spike; alternate explanations accompany each supported cause', () => {
  const w = {
    recorded: true,
    goods: 200000,
    orders: 20,
    active: 7,
    priced: 20,
    identified: 20,
    fresh: 10,
    returning: 10,
    discount: 0,
    profit: 20000,
    campaigns: 0,
    units: 20,
    requests: 3,
    pending: 1,
    expensive: 0,
    stockDrop: 0,
    lost: 0,
    compared: 0,
    cheaper: 0,
    missing: 0,
    common: 0,
    matchedPrice: 0,
  };
  const roots = investigate([
    {
      ...w,
      goods: 100000,
      returning: 5,
      orders: 15,
      identified: 15,
      priced: 15,
      reference: [90000, 110000, 100000, 105000],
    },
    w,
  ]);
  const r = roots.find((v) => v.id === 'return');
  assert.equal(r.strength, 1);
  assert.match(r.path[0], /جهش/);
  assert.match(r.path[1], /پیگیری/);
  assert.equal(r.path.length, 4);
});
test('management exercises require distinct, recent and undisrupted evidence', () => {
  const h = Array.from({ length: 3 }, (_, i) => ({
    started: plusDays(date, -i - 2),
    due: plusDays(date, -i - 2),
    closed: plusDays(date, -i - 1),
    confidence: 9,
    target: 3,
    done: 1,
    checks: [],
    focus: 'orders',
    review: { decision: 'adapt' },
  }));
  assert.deepEqual(patterns([h[0], h[0]], date), []);
  assert.deepEqual(patterns([h[0], { ...h[1], review: { disrupted: 'تعطیل' } }], date), []);
  assert.equal(patterns(h, date)[0].n, 3);
  assert.match(managerCycle({ profile: {}, history: h }, 'orders', date).task, /نصف/);
});
test('data with low effective sample size cannot lift a channel from two isolated wins', () => {
  const rounds = [1, 2].map((n) => ({
    date: plusDays(date, -n),
    attempts: 1,
    wins: 1,
    net: 1000,
    late: false,
  }));
  assert.deepEqual(interpret({ contacts: { rounds, last: rounds[0].date, lesson: '' } }, date).preferred, []);
});
test('quality study rules out a simultaneous material discount shift', () => {
  const x = schedulePairs('2026-10-01', () => true, 0);
  x.design = 'quality';
  x.log = {};
  const days = Array.from({ length: 28 }, (_, i) => {
    let date = plusDays(x.start, i),
      fresh = x.extra.includes(date);
    x.log[date] = 'yes';
    return {
      date,
      events: 10,
      valid: true,
      profit: fresh ? 40000 : 20000,
      sales: fresh ? 200000 : 100000,
      promo: 0,
      orders: fresh ? 20 : 10,
      identified: 10,
      discount: fresh ? 50000 : 0,
    };
  });
  const impact = evaluate(x, days, date, true, false, true);
  assert.equal(impact.status, 'unclear');
  assert.match(impact.warning, /تخفیف/);
});
test('holidays alone are not interruptions; a genuine halt prevents even manual spending', async () => {
  const rows = series(7);
  const f = outlook(rows, date);
  const d = planDay(pace(0, 5000000, 10, f), [channel], resources({ dailyCash: 10000 }));
  assert.equal(d.lines.length, 0);
  assert.equal((await board(d)).best.rows.length, 0);
  for (let i = 133; i < 140; i++) rows[i].holiday = true;
  assert.equal(outlook(rows, date).weekly.interruption, false);
});
test('spoken budget works as the first coaching message, with currency conversion', () => {
  for (const [t, n] of [
    ['بودجه‌ام دو میلیون و سیصد و پنجاه هزار تومنه', 2350000],
    ['بودجه صد و بیست هزار ریال', 12000],
    ['بودجه‌ام ۲٬۰۰۰٬۰۰۰ تومان است', 2000000],
  ]) {
    assert.ok(growthIntent(t, []));
    assert.equal(parseLimits(t).value.budget, n);
  }
});
test('daily ceilings never capture explicit horizon decisions or follow-up portfolio edits', () => {
  const message =
    'کدام اقدام برای هدف شش ماهه با ۰ دقیقه وقت، بودجه ۳۰۰ هزار تومان و حداقل حاشیه سود ۱۵ درصد مناسب است؟';
  const history = [
    { role: 'user', text: message },
    { role: 'assistant', text: 'تصمیم برای هدف' },
  ];
  assert.equal(growthIntent(message, []), false);
  assert.equal(growthIntent('بودجه ۳۰۰ هزار تومان', history), false);
  assert.equal(growthIntent('فقط ۰ دقیقه وقت دارم', history), false);
  assert.equal(growthIntent('کدام اقدام برای هدف سه ماهه با بودجه ۳۰۰ هزار تومان مناسب است؟', []), false);
  assert.equal(growthIntent('بودجه‌ام امروز پانصد هزار تومنه', []), true);
});

import { promiseFor, outcome, costConflict, totals, reserve, resourceLedger } from '../src/lib/growth-outcome.ts';
import { quality } from '../src/lib/growth-quality.ts';
import { compareActions, ownerOptions } from '../src/lib/growth-board.ts';
import { substantialProof } from '../src/lib/growth-cycle.ts';
import { coachResponse } from '../src/lib/growth-guidance.ts';
const dualPace = () => ({
  ...pace(0, 4000000),
  profitGoal: 2000000,
  forecast: { ...fore, profit: { point: 50000, week: 350000 } },
});
function pastWeek(age = 0, net = 20000, sales = 100000) {
  const p = dualPace(),
    closed = plusDays(date, -age),
    due = plusDays(closed, -1),
    started = plusDays(due, -6);
  const portfolio = { ...manual, net: 20000, rows: ownerOptions({ price: manual }) };
  return {
    started,
    due,
    closed,
    metric: 'goods',
    threshold: 2200000,
    minuteValue: 0,
    portfolio,
    target: 1,
    done: 1,
    initial: { asOf: plusDays(started, -1), reliable: true, amount: 1500000, profit: 350000 },
    forecastRecord: promiseFor(p, portfolio, 100000, 20000),
    focus: 'margin',
    review: {
      result: { pace: p },
      decision: 'repeat',
      outcome: 'met',
      actualMinutes: 10,
      extraCost: 10000,
      observation: { asOf: due, reliable: true, amount: 2100000 + sales, profit: 360000 + net },
    },
  };
}
test('economic loss, adaptation and stop reject a method but allow an actual alternative', async () => {
  const d = planDay(pace(0, 4000000), [], resources({ dailyCash: 10000 }));
  for (const decision of ['adapt', 'stop', 'repeat']) {
    const h = pastWeek(0, decision === 'repeat' ? -5000 : 20000);
    h.review.decision = decision;
    h.review.resourceDays = [{ day: h.started, cash: 10000, minutes: 10 }];
    const j = { ...journal, history: [h] };
    assert.equal((await board(d, j)).best.rows.length, 0);
    const replaced = {
      ...j,
      profile: { scenarios: { date, items: { price: { ...manual, title: 'قیمت ویژه پیش فروش' } } } },
    };
    assert.equal((await board(d, replaced)).best.rows.length, 1);
  }
});
test('acceptance anchor, two projections and changed goal govern the review', () => {
  for (const a of [pastWeek(0, 1000), pastWeek(0, 20000, -500000)]) {
    assert.notEqual(reviewAdvice(a, a.review).kind, 'promising');
    assert.equal(outcome(a, a.review).win, false);
  }
  const a = pastWeek();
  assert.ok(outcome(a, a.review).win);
  assert.equal(reviewAdvice(a, a.review).kind, 'promising');
  assert.equal(outcome(a, { ...a.review, actualMinutes: 11 }).win, false);
  a.review.result.pace.target++;
  assert.equal(quality({ history: [a] }, date).now.n, 0);
  const legacy = pastWeek(0, 1000);
  delete legacy.forecastRecord;
  assert.notEqual(reviewAdvice(legacy, legacy.review).kind, 'promising');
});
test('totals cannot erase direct and time charges or spend capital twice', async () => {
  const a = pastWeek();
  const r = { ...a.review, components: [{ data: { cash: 40000, minutes: 10 } }] };
  assert.ok(costConflict(r));
  assert.equal(reviewAdvice(a, r).change, null);
  assert.throws(() => totals(40000, 0, true));
  assert.equal(totals(40000, 40000, true), 40000);
  const b = { ...a, started: date, review: { ...a.review, components: [{ key: 'price', complete: true }] } };
  b.portfolio.rows[0].capital = 12000;
  const j = { history: [b], profile: { ...journal.profile, purchaseCash: 12000 } };
  for (const reserved of [undefined, reserve(j, date)]) {
    const d = planDay(pace(0, 4000000), [], { ...resources({ dailyCash: 10000, minutes: 10 }), reserved });
    const x = await board(d, j);
    assert.deepEqual([x.policy.cash, x.policy.minutes, x.policy.capital], [0, 0, 0]);
  }
  assert.equal(
    compareActions(ownerOptions({ price: { ...manual, sales: 0 } }), {
      gap: 50000,
      profitGap: 0,
      cash: 10000,
      minutes: 10,
      value: 0,
      margin: 0,
      capital: 0,
      blocked: [],
    }).best.rows.length,
    0,
  );
});
test('small receipts never mask an abrupt collapse in any position of a full week', () => {
  for (let day = 133; day < 140; day++)
    for (const amount of [1000, 5000, 10000, 30000, 60000, 100000, 150000, 200000, 300000]) {
      const rows = series(7);
      Object.assign(rows[day], { sales: amount, orders: 1, profit: 100 });
      const f = outlook(rows, date);
      assert.ok(f.weekly.collapse && f.weekly.weak && f.sales.weak);
      assert.ok(planDay(pace(0, 4000000, 10, f), [channel], resources({})).guard);
    }
  const rows = series(7);
  rows.slice(133, 140).forEach((d) => (d.holiday = true));
  assert.equal(outlook(rows, date).weekly.collapse, false);
});
test('daily money is not inferred from other horizons, unit costs or exhausted amounts', () => {
  for (const m of [
    'بودجه ۵۰۰ هزار تومان در هفته',
    'سقف هزینه این ماه ۵ میلیون تومان است',
    'بودجه ۵۰ هزار تومان برای هر تماس',
    'بودجه روزانه من ۳۰۰ هزار تومان بوده، الان فقط ۵۰ هزار دارم',
    'بودجه ۳۰۰ هزار تومان دارم ولی ۲۵۰ هزارش خرج شده',
  ]) {
    assert.ok(parseLimits(m).question);
    assert.deepEqual(parseLimits(m).value, {});
  }
});
test('numbered or negated proofs and disrupted dates do not train management judgments', () => {
  assert.equal(substantialProof('امروز اصلاً هیچ کاری انجام ندادم 1'), false);
  const entries = Array.from({ length: 6 }, (_, i) => {
    const due = plusDays(date, -1 - i);
    return {
      started: due,
      closed: date,
      due,
      practice: { key: 'time' },
      review: { practiceResult: 'applied', practiceProof: 'امروز پیگیری کردم و نتیجه ثبت شد ' + i },
      checks: [{ done: 1, day: due }],
      done: 1,
      target: 1,
    };
  });
  assert.equal(skillProgress(entries).supported, 1);
  const h = entries.map((a) => ({ ...a, done: 0, confidence: 10, review: { disrupted: 'تعطیلی اضطراری' } }));
  assert.equal(managerCycle({ history: h, profile: {} }, 'orders', date).smaller, false);
});
test('spike, fewer days and campaign changes remain visible together', () => {
  const w = {
    recorded: true,
    goods: 200000,
    orders: 20,
    active: 7,
    priced: 20,
    identified: 20,
    fresh: 10,
    returning: 10,
    profit: 20000,
    campaigns: 0,
    requests: 0,
    units: 20,
    discount: 0,
    common: 0,
    pending: 0,
    stockDrop: 0,
    lost: 0,
    expensive: 0,
    cheaper: 0,
    compared: 0,
    missing: 0,
    matchedPrice: 0,
  };
  const [r] = investigate([
    {
      ...w,
      active: 5,
      campaigns: 2,
      goods: 100000,
      orders: 15,
      returning: 5,
      priced: 15,
      identified: 15,
      reference: [90000, 110000, 100000, 105000],
    },
    w,
  ]);
  for (const token of ['جهش', 'روزهای فروش', 'کمپین']) assert.ok(r.hold.includes(token));
});
test('quality separates two independent quarters, rejects duplicates, drives the next choice and chat', async () => {
  const recent = [0, 7, 14, 21, 28].map((n) => pastWeek(n, 1000));
  const old = [90, 97, 104, 111, 118].map((n) => pastWeek(n));
  const j = { ...journal, history: [], outcomeHistory: [...recent, ...old, pastWeek(7), pastWeek(180)] };
  const q = quality(j, date);
  assert.deepEqual(
    [q.now.wins, q.now.n, q.before.wins, q.now.netError, q.now.salesGain, q.now.profitGain],
    [0, 5, 5, 19000, 500000, 5000],
  );
  assert.match(q.trend, /واحد درصد/);
  const d = planDay(pace(0, 4000000), [], resources({ dailyCash: 10000 }));
  assert.equal((await board(d, j)).best.rows.length, 0);
  const question = 'کیفیت پیشنهادهای کیمیاگر';
  assert.ok(growthIntent(question, []));
  assert.match(coachResponse(question, j, { plan: { choice: 'orders' } }, date), /۹۰ روز/);
});
test('daily outcomes use the frozen point once and require costed, recorded data', () => {
  const p = { ...dualPace(), today: 450000 };
  const a = {
    started: plusDays(date, -1),
    due: plusDays(date, -1),
    target: 1,
    done: 1,
    minuteValue: 500,
    forecastRecord: promiseFor(
      p,
      [{ key: 'contacts', sales: 100000, economic: 15000, minutes: 10, cost: 5000 }],
      100000,
      10000,
    ),
  };
  const r = {
    result: { pace: p },
    finalDay: { sales: 550000, profit: 75000, costsKnown: true, recorded: true },
    actualMinutes: 10,
    extraCost: 5000,
  };
  assert.ok(outcome(a, r).win);
  assert.match(outcome(a,{...r,result:{pace:{...p,choiceVersion:'2'}}}).reason,/هدف تغییر/);
  for (const other of [
    { disrupted: 'بحران' },
    { actualMinutes: undefined },
    { campaign: {} },
    { finalDay: { ...r.finalDay, recorded: false } },
  ])
    assert.ok(outcome(a, { ...r, ...other }).reason);
});


test('multi-day resource consumption is charged on the actual date, unknown dates reserve conservatively', () => {
  const a = pastWeek();
  const j = { history: [a] };
  assert.equal(reserve(j, a.closed).cash, 10000);
  assert.equal(reserve(j, a.closed).minutes, 10);
  assert.equal(reserve(j, a.due).cash, 10000);
  assert.equal(reserve(j, plusDays(a.closed, 1)).cash, 0);
  a.review.resourceDays = resourceLedger([{ day: a.due, cash: 10000, minutes: 10 }], a.started, a.closed, 10000, 10);
  assert.equal(reserve(j, a.due).cash, 10000);
  assert.equal(reserve(j, a.closed).cash, 0);
  assert.equal(reserve(j, a.started).minutes, 0);
  assert.throws(() => resourceLedger([{ day: a.due, cash: 1, minutes: 10 }], a.started, a.closed, 10000, 10));
  assert.throws(() => resourceLedger([{ day: a.due, cash: 10000, minutes: 10 }, { day: a.due, cash: 0, minutes: 0 }], a.started, a.closed, 10000, 10));
  assert.throws(() => resourceLedger([{ day: plusDays(a.closed, 1), cash: 10000, minutes: 10 }], a.started, a.closed, 10000, 10));
  a.review.resourceDays = [{ day: a.due, cash: 1, minutes: 10 }];
  assert.equal(reserve(j, a.closed).cash, 10000);
});
test('same-day review cannot count as a mature daily or weekly result', () => {
  const a = pastWeek();
  a.closed = a.due;
  assert.equal(outcome(a, a.review).reason, 'مرور زودهنگام');
  assert.equal(quality({ history: [a] }, date).now.n, 0);
  const p = dualPace();
  const d = { started: date, due: date, closed: date, target: 1, done: 1,
    forecastRecord: promiseFor(p, [{key:'contacts', sales:100000, economic:15000, minutes:10,cost:5000}]),
    review: { result:{pace:p}, finalDay:{sales:400000,profit:80000,costsKnown:true,recorded:true},actualMinutes:10,extraCost:5000 } };
  assert.equal(outcome(d,d.review).reason,'مرور زودهنگام');
  d.closed = plusDays(date,1);
  assert.equal(outcome(d,d.review).reason,'');
  assert.equal(quality({history:[d]},d.closed).now.n,1);
});
