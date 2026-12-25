import { test } from 'node:test';
import assert from 'node:assert/strict';
import { pulseAdvice } from '../src/lib/growth-pulse.ts';
import { TIMETABLE } from '../scripts/worker.mjs';
import { client, asClaims, asRole, ownerOf, tenant, expectSqlError } from './helpers.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { plusDays } from '../src/lib/coaching.mjs';

const day = '2026-12-25';
const plan = {
  target: 10,
  done: 2,
  started: '2026-12-20',
  due: '2026-12-26',
  unit: 'تماس',
  counter: 'contacts',
  checks: [],
  confidence: 8,
};
const facts = { day, cue: 'daily', recentCount: 0, misses: 0 };
const advice = (a, changes = {}, profile = {}, asOf = day) =>
  pulseAdvice({ ...facts, ...changes }, { active: a, profile }, asOf);
test('clock uses half-hour slots and retry', () => {
  const j = TIMETABLE.find((x) => x.job === 'growth-pulse');
  assert.equal(j.every, 30);
  assert.ok(j.attempts > 1);
});
test('recompute today quota, cap by minutes, respect restrictions and avoid speculative drafts', () => {
  assert.equal(advice(plan).cue, 'adjust');
  assert.match(advice(plan).draft, /۴ تماس/);
  assert.match(advice(plan, {}, { minutes: 2 }).draft, /۱ تماس/);
  assert.doesNotMatch(
    advice(plan, {}, { todayLimits: { date: day, value: { contacts: true } } }).draft,
    /تماس/,
  );
  assert.doesNotMatch(advice(plan, {}, { contactCost: 5000, dailyCash: 0 }).draft, /تماس/);
  assert.doesNotMatch(advice({ ...plan, experiment: {} }).draft, /تماس/);
  assert.equal(advice({ ...plan, done: 10 }).cue, 'complete');
  assert.equal(advice({ ...plan, done: 10 }).draft, '');
  assert.equal(advice(plan, {}, {}, '2026-01-01').href, '/growth#pulse-follow');
  assert.match(advice(plan, {}, {}, '2026-01-01').hints[0], /تاریخ/);
});
test('repeat barrier, confidence, missed appointments, proposal only', () => {
  const a = { ...plan, checks: [{ barrier: 'time' }] };
  const before = JSON.stringify(a);
  const out = advice(a, { repeatBarrier: true });
  assert.equal(out.support, true);
  assert.match(out.draft, /کمبود وقت/);
  assert.equal(out.check, '1');
  assert.equal(advice(a, { misses: 2, cue: 'weekly' }).cue, 'weekly');
  assert.equal(advice(a, { misses: 2, cue: 'weekly' }).support, true);
  assert.match(advice({ ...plan, confidence: 4 }).draft, /۱ تماس/);
  assert.equal(JSON.stringify(a), before);
});
test('next target gated by history, no target writes, pace uses remaining gap only once', () => {
  const goal = { cue: 'renew', recent: 28000, previous: 56000, daysSold: 18 };
  assert.match(advice(null, goal).text, /۹۰٬۰۰۰/);
  assert.doesNotMatch(advice(null, { ...goal, daysSold: 2 }).text, /۹۰٬۰۰۰/);
  assert.equal(advice(null, { cue: 'alternative' }).href, '/growth#action-board');
  assert.equal(advice(null, { cue: 'gap' }).href, '/growth#daily');
  assert.equal(advice(null, { cue: 'goal' }).href, '/goal');
  assert.match(
    advice(null, {
      cue: 'gap',
      goalEnd: '2026-12-26',
      goalStart: '2026-12-01',
      amount: 2000,
      actual: 1200,
      salesCount: 5,
    }).hints[0],
    /۴۰۰/,
  );
});
const seller = seedUuid('seller:negarin');
const q = 'select public.owner_growth_pulse() as f';
test('private scheduled session, stale expiry, updates, boundaries and all counter sources', async () => {
  const db = client();
  await db.connect();
  const first = async (sql, v = []) => (await db.query(sql, v)).rows[0];
  try {
    await asClaims(db, ownerOf(seller), async () => {
      const uid = ownerOf(seller).sub;
      const d = (await first(q)).f.day;
      const rev = (await first("select public.growth_read('brief') as j")).j.revision;
      await db.query("select public.growth_write('start',$1,$2)", [
        rev,
        { ...plan, action: 'private action', due: plusDays(d, 10), since: new Date().toISOString() },
      ]);
      await expectSqlError(db, 'select public.job_growth_pulse()', [], '42501');
      await expectSqlError(db, 'select public.job_growth_due()', [], '42501');
      await expectSqlError(db, 'select * from app.growth_pulses', [], '42501');
      await asRole(db, 'app_worker', async () => {
        await db.query('select public.job_growth_pulse()');
        await db.query('select public.job_growth_pulse()');
        await expectSqlError(db, q, [], '42501');
      });
      const result = (await first(q)).f;
      assert.ok(result.stamp);
      assert.equal(result.cue, 'daily');
      assert.ok(!JSON.stringify(result).includes('private action'));
      await db.query("select public.growth_write('check',$1,$2)", [rev + 1, { done: 1, barrier: 'time' }]);
      assert.equal((await first(q)).f.stamp, undefined);
      await asRole(db, 'none', async () => {
        assert.equal(
          (
            await first('select count(*)::int as n from app.growth_pulses where seller=$1 and author=$2', [
              seller,
              uid,
            ])
          ).n,
          1,
        );
        const scan = async (changes) => {
          await db.query(
            'update app.growth_journal set active=active||$3::jsonb where seller=$1 and author=$2',
            [seller, uid, changes],
          );
          return (await first('select app.growth_scan($1,$2) as f', [seller, uid])).f;
        };
        for (const counter of [
          'contacts',
          'addons',
          'expenses',
          'decisions',
          'close',
          'stocktake',
          'prices',
          'inquiries',
          'followup',
          'reasons',
        ]) {
          assert.equal((await scan({ counter })).done, 0, counter);
        }
        assert.equal((await scan({ counter: '', started: plusDays(d, -2), done: 0 })).cue, 'adjust');
        assert.equal((await scan({ done: 10 })).cue, 'complete');
        assert.equal(
          (await scan({ done: 1, checks: [{ barrier: 'time' }, { barrier: 'time' }] })).cue,
          'help',
        );
        assert.equal((await scan({ started: plusDays(d, -7), checks: [] })).cue, 'weekly');
        assert.equal((await scan({ started: plusDays(d, -30) })).cue, 'monthly');
        assert.equal((await scan({ checks: [{ day: d, session: { due: d } }] })).cue, 'appointment');
        assert.equal((await scan({ due: d })).cue, 'final');
        assert.equal((await scan({ due: plusDays(d, -1) })).cue, 'review');
        await db.query("update app.growth_pulses set stamp=now()-interval '2 hours' where seller=$1", [
          seller,
        ]);
      });
      await asRole(db, 'app_worker', async () => {
        await db.query('select public.job_growth_pulse()');
        assert.equal((await first('select public.job_growth_due() as ok')).ok, true);
      });
      assert.equal((await first(q)).f.cue, 'review');
      const set = (c) => db.query("select set_config('request.jwt.claims',$1,true)", [JSON.stringify(c)]);
      for (const c of [
        tenant(seller),
        { ...tenant(seller), seller_role: 'owner' },
        { ...ownerOf(seller), seller_id: seedUuid('seller:arian') },
        { sub: uid, kimia_team: true, role: 'authenticated' },
      ]) {
        await set(c);
        await expectSqlError(db, q, [], '42501');
      }
    });
  } finally {
    await db.end();
  }
});
test('scheduled coverage excludes live reads and retries, expires after seven days', async () => {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(seller), async () => {
      const read = async () => (await db.query(q)).rows[0].f;
      const tick = () =>
        asRole(db, 'app_worker', async () => {
          await db.query('select public.job_growth_pulse()');
        });
      await asRole(db, 'none', () => db.query('delete from app.growth_pulses where seller=$1', [seller]));
      assert.equal((await read()).slots, undefined);
      await tick();
      await tick();
      assert.equal((await read()).slots, 0);
      const age = async (n) =>
        asRole(db, 'none', async () => {
          await db.query(
            "update app.growth_pulses set first_slot=first_slot-$2::bigint,stamp=stamp-$2::bigint*interval '30 minutes' where seller=$1",
            [seller, n],
          );
        });
      await age(3);
      assert.equal((await read()).scanned, 1);
      assert.equal((await read()).slots, 3);
      await tick();
      await tick();
      await age(1);
      assert.equal((await read()).scanned, 2);
      assert.equal((await read()).slots, 4);
      await age(337);
      assert.equal((await read()).scanned, 0);
      assert.equal((await read()).slots, 336);
    });
  } finally {
    await db.end();
  }
});
test('explicit goal survives an edit to another period and shop totals cannot leak across stores', async () => {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(seller), async () => {
      const read = async () => (await db.query(q)).rows[0].f;
      const d = (await read()).day;
      for (const h of [3, 6])
        await db.query(
          'insert into public.revenue_goals(horizon_months,month_start,month_end,target) values ($1,$2,$2::date+($1*29),$3)',
          [h, d, h * 100000],
        );
      await db.query('select public.choose_coaching_goal(3,$1,$1::date,0)', [d]);
      await db.query(
        'update public.revenue_goals set updated_at=clock_timestamp(),target=888888 where horizon_months=6',
      );
      const pulse = await read();
      assert.equal(pulse.amount, 300000);
      assert.equal(pulse.goalEnd, plusDays(d, 87));
      await db.query("select set_config('request.jwt.claims',$1,true)", [
        JSON.stringify(ownerOf(seedUuid('seller:arian'))),
      ]);
      assert.notEqual((await read()).amount, 300000);
    });
  } finally {
    await db.end();
  }
});
test('simulated day: 48 scheduled half hours run without owner reads and tolerate a retry', async () => {
  const db = client();
  await db.connect();
  try {
    await asClaims(db, ownerOf(seller), async () => {
      await asRole(db, 'none', () => db.query('delete from app.growth_pulses where seller=$1', [seller]));
      for (let i = 0; i < 48; i++) {
        await asRole(db, 'app_worker', async () => {
          await db.query('select public.job_growth_pulse()');
          if (i === 17) await db.query('select public.job_growth_pulse()');
        });
        await asRole(db, 'none', () =>
          db.query(
            "update app.growth_pulses set first_slot=first_slot-1,stamp=stamp-interval '30 minutes' where seller=$1",
            [seller],
          ),
        );
      }
      const f = (await db.query(q)).rows[0].f;
      assert.equal(f.slots, 48);
      assert.equal(f.scanned, 48);
    });
  } finally {
    await db.end();
  }
});
