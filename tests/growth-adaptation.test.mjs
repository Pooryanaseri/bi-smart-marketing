import test from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { plusDays } from '../src/lib/coaching.mjs';
import { adapt, experience, marketSignals, patterns } from '../src/lib/growth-adaptation.ts';
import { pulseAdvice } from '../src/lib/growth-pulse.ts';
import { client, asClaims, asRole, ownerOf, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
const day = '2026-12-25';
const at = (n) => plusDays(day, -n);
const base = { n: 20, sales: 200000, profit: 30000, days: 6 };
const signal = { records: [], nowWeek: base, priorWeek: base, products: 0, priceMove: null };
const a = {
  target: 10,
  done: 1,
  started: at(5),
  due: at(-1),
  unit: 'تماس',
  counter: 'contacts',
  focus: 'orders',
  checks: [],
  confidence: 8,
};
const j = { active: a, profile: {} };
function pulse(signals, active = a, profile = {}, analysis = day, cue = 'daily') {
  return pulseAdvice({ signals, day, cue, misses: 0, recentCount: 0 }, { active, profile }, analysis);
}
function record(n, extra = {}) {
  return {
    closed: at(n),
    started: at(n + 7),
    due: at(n + 1),
    simple: true,
    same: true,
    clean: true,
    target: 10,
    done: 10,
    threshold: 120,
    base: 100,
    end: 125,
    baseProfit: 70,
    endProfit: 100,
    rate: 1,
    cost: 0,
    minutes: 20,
    decision: 'repeat',
    outcome: 'met',
    checks: [],
    startDay: at(n + 8),
    endDay: at(n + 1),
    ...extra,
  };
}
test('price signal needs three distinct products, not a single outlier', () => {
  assert.equal(marketSignals({ ...signal, products: 2, priceMove: -0.3 }).change, '');
  assert.equal(marketSignals({ ...signal, products: 5, priceMove: -0.03 }).change, '');
  assert.equal(pulse({ ...signal, products: 3, priceMove: -0.2 }).market, 'prices');
});
test('replan based on transactions, basket or margin, skip sparse and uneven activity', () => {
  for (const [update, kind] of [
    [{ n: 14 }, 'orders'],
    [{ sales: 150000 }, 'basket'],
    [{ profit: 15000 }, 'margin'],
    [{ n: 9 }, ''],
    [{ days: 4, n: 10 }, ''],
  ]) {
    const result = pulse({ ...signal, nowWeek: { ...base, ...update } });
    assert.equal(result.market, kind);
    if (kind) {
      assert.equal(result.strategy, 'verify');
      assert.match(result.scheduleLine, /۰ تماس/);
      assert.equal(result.check, '1');
    }
  }
});
test('replanning never changes an accepted commitment, experiment, budget or stale day', () => {
  const x = { ...signal, nowWeek: { ...base, n: 10 } };
  const before = JSON.stringify(a);
  for (const r of [
    pulse(x, { ...a, experiment: {} }),
    pulse(x, { ...a, portfolio: {} }),
    pulse(x, a, { minutes: 0 }),
    pulse(x, a, {}, at(1)),
    pulse(x, a, { contactCost: 23, dailyCash: 5 }),
  ]) {
    assert.equal(r.scheduleLine.includes('۱ تماس'), false);
    assert.equal(r.strategy, '');
  }
  assert.equal(pulse(x, { ...a, due: at(1) }, {}, day, 'review').href, '/growth#pulse-review');
  assert.equal(JSON.stringify(a), before);
});
test('same-day duplicates and automatic entries cannot establish a recurring barrier; correction wins', () => {
  const checks = [
    { day: at(1), barrier: 'time' },
    { day: at(1), barrier: 'time' },
    { day: at(2), barrier: 'time', automatic: true },
  ];
  assert.equal(patterns([], { ...a, checks }, day).days, 1);
  const records = [1, 15, 32].map((n) => record(n, { checks: [{ day: at(n + 1), barrier: 'skills' }] }));
  const x = pulse({ ...signal, records });
  assert.equal(x.strategy, 'practice');
  assert.equal(x.suggestedBarrier, 'skills');
  assert.equal(
    pulse({ ...signal, records }, { ...a, checks: [{ day, barrier: 'none' }] }).suggestedBarrier,
    '',
  );
});
test('repeated outcomes learn different interventions for the same barrier; waiting does not count', () => {
  const rows = [1, 21, 41].map((n) =>
    record(n, {
      checks: [
        { day: at(n + 1), session: true, result: 'blocked', barrier: 'time' },
        { day: at(n + 2), session: true, barrier: 'time', strategy: 'split' },
      ],
    }),
  );
  assert.equal(patterns(rows, a, day).choice, 'delegate');
  rows[0].checks[0].result = 'waiting';
  assert.equal(patterns(rows, a, day).choice, 'split');
  assert.equal(patterns([], a, day).choice, undefined);
});
test('manager can identify time, skills, priority and resources independently', () => {
  for (const [barrier, method] of Object.entries({
    time: 'split',
    motivation: 'priority',
    skills: 'practice',
    stock: 'source',
    money: 'free',
    staff: 'delegate',
    worry: 'permission',
  })) {
    const out = pulse(signal, { ...a, checks: [{ day, barrier }] });
    assert.equal(out.strategy, method);
    assert.ok(out.draft);
  }
});
test('ignore duplicate, overlapping, stale, incomplete and inconsistent comparisons', () => {
  const rows = [
    record(1),
    record(1),
    record(7),
    record(370),
    record(20, { same: false }),
    record(40, { cost: null }),
    record(60, { done: 9 }),
    record(80, { outcome: 'miss' }),
    record(100, { clean: false }),
    record(120, { simple: false }),
    record(150, { endDay: day }),
  ];
  assert.equal(experience(rows, day).trials, 1);
  assert.equal(experience(rows, day).strong, false);
});
test('recent losses, stops and time price override repeated earlier wins', () => {
  const wins = [record(20), record(40), record(60)];
  assert.equal(experience(wins, day).strong, true);
  for (const r of [
    record(1, { cost: 15 }),
    record(1, { minutes: 41 }),
    record(1, { decision: 'stop', clean: false }),
    record(1, { decision: 'adapt' }),
  ]) {
    const out = pulse({ ...signal, records: [r, ...wins] });
    assert.equal(out.strategy, 'switch');
    assert.equal(out.check, '1');
  }
  assert.equal(
    pulse({ ...signal, records: [record(1, { cost: 20 }), ...wins] }, null).href,
    '/growth#action-board',
  );
  assert.equal(experience([record(203), record(230), record(270)], day).strong, false);
});
test('actual time history caps current work and previous stop is respected', () => {
  const records = [1, 22, 47].map((n) => record(n, { minutes: 50, rate: 0 }));
  assert.match(pulse({ ...signal, records }).scheduleLine, /۳ تماس/);
  assert.equal(pulse(signal, a, { memory: { contacts: { pause: 'توقف' } } }).strategy, 'switch');
});
test('database owner projection pairs unchanged active products, strips private text and scopes stores', async () => {
  const db = client();
  await db.connect();
  const seller = seedUuid('seller:negarin');
  const one = async (s, p = []) => Object.values((await db.query(s, p)).rows[0])[0];
  try {
    await asClaims(db, ownerOf(seller), async () => {
      const read = () => one('select public.owner_growth_pulse()');
      const d = (await read()).day;
      const rev = (await one("select public.growth_read('brief')")).revision;
      await expectSqlError(
        db,
        'select app.growth_signals($1,$2,current_date,null)',
        [seller, ownerOf(seller).sub],
        '42501',
      );
      const ids = (await db.query('select id from public.products order by id limit 4')).rows;
      assert.equal(ids.length, 4);
      for (const [i, p] of ids.entries()) {
        const id = (
          await one("select public.track_competitor_product($1,$2,'manual',null)", [p.id, randomUUID()])
        ).tracking_id;
        for (const n of [10, 2])
          await one("select public.record_competitor_price($1,$2,$3,$4,'manual',$5)", [
            id,
            n === 10 ? 100 : 80,
            i === 3 && n === 2 ? 'out_of_stock' : 'in_stock',
            plusDays(d, -n) + 'T12:00:00Z',
            randomUUID(),
          ]);
      }
      const plan = {
        ...a,
        due: d,
        action: 'private note',
        tactic: 'private tactic',
        metric: 'goods',
        period: 'week',
        threshold: 24,
      };
      const write = (op, n, data) => db.query('select public.growth_write($1,$2,$3)', [op, rev + n, data]);
      await write('start', 0, plan);
      await write('check', 1, {
        done: 1,
        barrier: 'time',
        session: { strategy: 'split', next: 'private follow-up' },
      });
      await write('review', 2, { decision: 'adapt', lesson: 'private lesson' });
      await write('start', 3, plan);
      await asRole(db, 'app_worker', () => db.query('select public.job_growth_pulse()'));
      const r = await read();
      assert.ok(r.stamp);
      assert.equal(r.signals.products, 3);
      assert.ok(Math.abs(r.signals.priceMove + 0.2) < 1e-6);
      assert.equal(r.signals.records[0].same, true);
      assert.equal(r.signals.records[0].checks[0].strategy, 'split');
      assert.ok(!JSON.stringify(r.signals).includes('private'));
      await db.query("select set_config('request.jwt.claims',$1,true)", [
        JSON.stringify(ownerOf(seedUuid('seller:arian'))),
      ]);
      assert.equal((await read()).signals.records.length, 0);
    });
  } finally {
    await db.end();
  }
});
test('confidence discrepancy uses distinct resolved dates and needs three recent reports', () => {
  const records = [1, 21, 41].map((n) =>
    record(n, {
      checks: [
        { day: at(n + 1), session: true, result: 'part', barrier: 'none' },
        { day: at(n + 2), session: true, barrier: 'none', confidence: 9 },
      ],
    }),
  );
  assert.equal(patterns(records, a, day).smaller, true);
  assert.match(pulse({ ...signal, records }).scheduleLine, /۱ تماس/);
  assert.equal(patterns([records[0], records[0], records[1]], a, day).smaller, false);
  records[0].checks[0].result = 'waiting';
  assert.equal(patterns(records, a, day).smaller, false);
});
