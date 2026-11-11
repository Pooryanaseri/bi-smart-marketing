// Migration 0173: «کارنامه ابزارها» — each night's promise of every profit-goal tool kept (by the worker only), and per
// tool the promise of the period's start, what it brought (by its measure) and its uses. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (s) => ({ sub: '00000000-0000-0000-0000-00000000a0d2', role: 'authenticated', seller_id: s });
const day = (iso, n) => new Date(Date.parse(`${iso}T12:00:00Z`) + n * 864e5).toISOString().slice(0, 10);
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('the worker keeps the night\'s promises (not the owner\'s leaks tool); nobody else can', async () => {
  await asClaims(db, JOB(A), async () => {
    const n = await asRole(db, 'app_worker', () => q1('SELECT public.keep_goal_levers($1::date) AS n', [SEED_ANCHOR]));
    assert.ok(n.n >= 13);
    const again = await asRole(db, 'app_worker', () => q1('SELECT public.keep_goal_levers($1::date) AS n', [SEED_ANCHOR]));
    assert.equal(again.n, n.n, 'a rerun replaces the night');
    const row = await asRole(db, 'none', () => q1('SELECT levers FROM public.goal_lever_history WHERE seller_id = $1 AND as_of = $2', [A, SEED_ANCHOR]));
    assert.ok(!row.levers.some((l) => l.key === 'leaks'));
    assert.ok(row.levers.every((l) => 'monthly' in l && 'once' in l && 'basis' in l));
  });
  await asClaims(db, ownerOf(A), () => expectSqlError(db, 'SELECT public.keep_goal_levers($1::date)', [SEED_ANCHOR], '42501'));
});

test('the scorecard: the promise kept at the period\'s start × days/30, the measured win-back, uses; per store', async () => {
  await asClaims(db, tenant(A), async () => {
    // a promise kept 30 days before the analysis date (and one 40 days before: further from the start, not used)
    await asRole(db, 'none', async () => {
      for (const [d, w] of [[day(SEED_ANCHOR, -30), 300000], [day(SEED_ANCHOR, -40), 999000]]) {
        await db.query(`INSERT INTO public.goal_lever_history (seller_id, as_of, levers) VALUES ($1, $2, $3)
          ON CONFLICT (seller_id, as_of) DO UPDATE SET levers = EXCLUDED.levers`,
          [A, d, JSON.stringify([{ key: 'winback', monthly: w, once: 0, basis: 'assumed' }, { key: 'markdown', monthly: 0, once: 450000, basis: 'estimated' }])]);
      }
    });
    const c = (await q1('SELECT public.goal_scorecard($1::date, 30) AS r', [SEED_ANCHOR])).r;
    assert.equal(c.promise_as_of, day(SEED_ANCHOR, -30));
    const by = Object.fromEntries(c.tools.map((t) => [t.key, t]));
    assert.equal(Number(by.winback.promised), 300000, 'monthly × 30/30');
    assert.equal(Number(by.markdown.promised), 450000, 'a one-off whole');
    const sb = (await db.query("SELECT sum(incremental_net_profit) FILTER (WHERE measured > 0) AS p, sum(campaigns)::int AS n FROM public.action_scoreboard(30) WHERE kind = 'manual_winback'")).rows[0];
    assert.equal(by.winback.realized == null ? null : Number(by.winback.realized), sb.p == null ? null : Math.round(Number(sb.p)));
    assert.equal(Number(by.winback.uses), sb.n ?? 0);
    assert.equal(by.winback.basis, 'measured');
    assert.equal(by.calls.basis, 'observed');
    assert.deepEqual([by.preorders.basis, Number(by.preorders.realized)], ['observed', 0], '0174: pick-ups are observed');
    assert.deepEqual([by.bundles.basis, by.bundles.realized], ['not_measured', null]);
    const c14 = (await q1('SELECT public.goal_scorecard($1::date, 14) AS r', [SEED_ANCHOR])).r;
    assert.equal(c14.promise_as_of, null, 'no promise kept near 14 days before: today\'s on the page');
    await expectSqlError(db, 'SELECT public.goal_scorecard($1::date, 3)', [SEED_ANCHOR], '22023');
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT public.goal_scorecard($1::date, 30) AS r', [SEED_ANCHOR])).r.promise_as_of, null, 'another store sees none of it');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.goal_lever_history WHERE seller_id <> $1', [B])).n, 0, 'only its own nights');
  });
});
