// Migration 0177: the goal checks its tools and the app's own optimism against what happened — a tool counts as much as
// it really brought of its promise (at most fully), and when the app's proposals were reached less than half the time
// over 3+ ended goals, the tools may add 15% instead of 30%. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { recentProfitFixture, asClaims, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const today = new Date().toISOString().slice(0, 10);
const back = (n) => new Date(Date.now() - n * 864e5).toISOString().slice(0, 10);
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => {
  await db.query('RESET ROLE'); await db.query("SET LOCAL session_replication_role = 'replica'");
  try { return await fn(); } finally { await db.query("SET LOCAL session_replication_role = 'origin'"); await db.query('SET LOCAL ROLE authenticated'); }
};

test('a tool counts as much as it really brought of its promise (at most fully)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const levers = async () => (await q1('SELECT public.goal_levers($1::date) AS g', [today])).g.levers;
    // a promise kept 90 days ago for every tool: 1,000,000 a month each (3,000,000 over the 90 days)
    const keys = (await levers()).map((l) => l.key);
    await asSuper(() => db.query(`INSERT INTO public.goal_lever_history (seller_id, as_of, levers) VALUES ($1, $2, $3)
      ON CONFLICT (seller_id, as_of) DO UPDATE SET levers = EXCLUDED.levers`,
      [A, back(90), JSON.stringify(keys.map((k) => ({ key: k, monthly: 1000000, once: 0, basis: 'assumed' })))]));
    const card = Object.fromEntries((await q1('SELECT public.goal_scorecard($1::date, 90) AS c', [today])).c.tools.map((t) => [t.key, t]));
    const W = { measured: 1, observed: 0.5, estimated: 0.5, assumed: 0.25, none: 0 };
    let checked = 0;
    for (const l of await levers()) {
      const t = card[l.key];
      const ratio = t.realized != null && Number(t.promised) > 0 ? Math.round(Math.min(Math.max(Number(t.realized) / Number(t.promised), 0), 1) * 1000) / 1000 : null;
      assert.equal(l.realized_ratio == null ? null : Number(l.realized_ratio), ratio, `${l.key} ratio`);
      const want = l.unused ? 0 : W[l.basis] * (ratio ?? 1);
      assert.ok(Math.abs(Number(l.weight) - want) < 1e-9, `${l.key} weight ${l.weight} vs ${want}`);
      if (ratio != null) checked++;
    }
    assert.ok(checked >= 1, 'at least one tool has a measured or observed result on this data');
  });
});

test('the app\'s track record: proposals reached less than half the time over 3+ ended goals -> 15%', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await recentProfitFixture(db,A);
    const plan = async () => (await q1(`SELECT public.goal_plan($1::date, $2::jsonb) AS p`,
      [today, JSON.stringify([{ horizon: 3, start: today, end: new Date(Date.now() + 90 * 864e5).toISOString().slice(0, 10) }])])).p.periods[0].proposal;
    assert.equal(Number((await plan()).cap_pct), 0.3);
    // three ended quarters whose app proposals were far above what the store made
    await asSuper(async () => {
      for (const [s, e] of [[back(400), back(311)], [back(310), back(221)], [back(220), back(131)]]) {
        await db.query(`INSERT INTO public.profit_goals (seller_id, month_start, month_end, target_profit, baseline, proposed, proposal, horizon_months)
          VALUES ($1, $2, $3, 9e11, 1e9, 9e11, '{}', 3)`, [A, s, e]);
      }
    });
    await db.query('RESET ROLE'); await db.query('DELETE FROM public.goal_levers_cache WHERE seller_id = $1', [A]); await db.query('SET LOCAL ROLE authenticated');
    const tr = (await q1('SELECT public.goal_track_record($1::date) AS t', [today])).t;
    assert.ok(tr.with_proposal >= 3 && tr.reached_proposed / tr.with_proposal < 0.5, JSON.stringify(tr));
    const p = await plan();
    assert.equal(Number(p.cap_pct), 0.15);
    assert.equal(Number(p.cap), Math.round(Number(p.baseline) * 0.15));
    assert.ok(Number(p.extra) <= Number(p.cap));
  });
});
