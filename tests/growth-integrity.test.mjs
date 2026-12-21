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
