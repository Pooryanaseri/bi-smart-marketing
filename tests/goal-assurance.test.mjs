// Migrations 0189 / 0190: a goal the app stands behind and the machinery that keeps it reached — the committed goal
// (the store's 1-in-10 bad period + tools covering the gap 1.5 times), kept with the goal; the supporter's recovery task
// against an internal line 10% above the goal, urgent when left undone; the execution record; the guarantee (a missed
// committed goal with the owner's decisions on time gives subscription months); the operator's reach rate. Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { goalOptions } from '../src/lib/goal-realism.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const addDays = (d, n) => { const x = new Date(`${d}T00:00:00Z`); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };
const proposal = async (months, asOf = SEED_ANCHOR) => {
  const l = (await q1('SELECT public.goal_levers($1::date) AS l', [asOf])).l;
  return (await q1('SELECT public.goal_period_proposal($1::date, $2::date, $1::date, $3::jsonb) AS p', [asOf, addDays(asOf, 30 * months - 1), JSON.stringify(l)])).p;
};
const actualOf = async (from, to) => Number((await q1(`SELECT coalesce(sum(net_profit), 0) AS p FROM public.v_valid_invoices
  WHERE status = 'completed' AND purchased_at >= app.day_start($1::date) AND purchased_at < app.day_start($2::date + 1)`, [from, to])).p);

test('0189: the committed goal — the 1-in-10 bad period of the store\'s own history + tools ÷ 1.5; never above the proposal', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const g = (await q1('SELECT app.goal_history_growths($1::date, 3) AS g', [SEED_ANCHOR])).g.map(Number);
    assert.ok(g.length >= 3);
    assert.deepEqual(g, [...g].sort((a, b) => a - b), 'sorted');
    const p = await proposal(3);
    const down = Math.min(g[Math.floor(0.1 * (g.length - 1))], 0);
    const tools = Math.min(Math.max(Number(p.levers_total), 0) / 1.5, p.cap == null ? Infinity : Number(p.cap));
    const want = Math.min(Math.max(Math.floor((Number(p.baseline) * (1 + down) + tools) / 100000) * 100000, 100000), Number(p.proposed));
    assert.equal(Number(p.committed), want);
    const cg = Number(p.committed) / Number(p.baseline) - 1;
    assert.deepEqual([p.committed_reach.reached, p.committed_reach.of], [g.filter((x) => x >= cg - 1e-9).length, g.length]);
    // the trend part stands on 9 of 10 past periods; the tools' part (÷ 1.5) is extra work the history cannot show
    assert.ok(g.filter((x) => x >= down - 1e-9).length / g.length >= 0.9, 'the trend part: reached in 9 of 10 past periods or more');
    if (Number(p.levers_total) <= 0) assert.ok(p.committed_reach.reached / p.committed_reach.of >= 0.9, 'no tools counted: the committed goal is the trend part (rounded down)');
    // Writes require a current business date. Compare the saved proposal for that same date.
    const { today } = await q1("SELECT (now() AT TIME ZONE app.business_tz())::date::text AS today");
    const current = await proposal(3, today);
    const r = (await q1('SELECT public.set_profit_goal(3, $1::date, $2::date, $1::date, $3) AS r', [today, addDays(today, 89), Number(p.proposed)])).r;
    assert.ok(r);
    assert.deepEqual((await q1('SELECT proposal FROM public.profit_goals WHERE horizon_months = 3 AND month_start = $1', [today])).proposal.committed, current.committed);
    // the page's options: the committed goal first, then the full plan
    const o = goalOptions(p, { growths: g });
    assert.equal(o[0].level, 'committed');
    assert.equal(o[0].target, want);
    assert.match(o[0].evidence, /از .* دوره/);
  });
});

test('0190: the recovery task watches goal + 10%, with the daily amount needed; undone two days it turns urgent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const start = addDays(SEED_ANCHOR, -10), end = addDays(SEED_ANCHOR, 19);
    const actual = await actualOf(start, SEED_ANCHOR);
    // a goal the store is behind on: well under the internal line on every day so far
    const target = Math.round(actual / (11 / 30) * 1.3);
    await asSuper(() => db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
      VALUES ($1, 1, $2, $3, $4, 1, 1, '{}')`, [A, start, end, target]));
    let t = (await q1('SELECT public.support_tasks($1::date) AS r', [SEED_ANCHOR])).r.tasks.find((x) => x.key === 'goal_behind');
    assert.ok(t, 'under the internal line: flagged');
    assert.equal(t.priority, 0, 'nothing done in two days, from the 9th day: urgent');
    assert.match(t.why, /روزی/);
    await db.query("SELECT public.support_task_done('goal_behind', $1::date, 10, NULL)", [addDays(SEED_ANCHOR, -1)]);
    t = (await q1('SELECT public.support_tasks($1::date) AS r', [SEED_ANCHOR])).r.tasks.find((x) => x.key === 'goal_behind');
    assert.equal(t.priority, 1, 'acted on yesterday: not urgent');
    const e = (await q1('SELECT public.goal_execution($1::date) AS e', [SEED_ANCHOR])).e;
    assert.ok(e.behind_days >= 1);
    assert.equal(e.acted_days, 1);
  });
});

test('0190: the guarantee — a missed committed goal gives a month when the owner decided on time; never twice; late decisions or off: none', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const start = addDays(SEED_ANCHOR, -95), end = addDays(SEED_ANCHOR, -15);
    const actual = await actualOf(start, end);
    await asSuper(async () => {
      await db.query(`INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until) VALUES ($1, 'base', now(), now() + interval '20 days')
        ON CONFLICT (seller_id) DO UPDATE SET paid_until = now() + interval '20 days'`, [A]);
      await db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
        VALUES ($1, 3, $2, $3, $4, 1, 1, jsonb_build_object('committed', $4::numeric))`, [A, start, end, Math.round(actual * 1.5)]);
      // decisions of the period all taken in time: the existing suggestions moved out of the period
      await db.query("UPDATE public.smart_suggestions SET created_at = $2::date - 400 WHERE seller_id = $1", [A, SEED_ANCHOR]);
      await db.query("UPDATE public.campaigns SET created_at = $2::date - 400 WHERE seller_id = $1", [A, SEED_ANCHOR]);
      await db.query("UPDATE public.bundle_offers SET created_at = $2::date - 400 WHERE seller_id = $1", [A, SEED_ANCHOR]);
    });
    const before = (await q1('SELECT paid_until FROM public.subscriptions')).paid_until;
    const [g] = (await q1('SELECT public.goal_guarantee_settle($1::date) AS g', [SEED_ANCHOR])).g;
    assert.deepEqual([g.status, g.months, Number(g.actual)], ['granted', 1, Math.round(actual)]);
    const afterGrant = (await q1('SELECT paid_until FROM public.subscriptions')).paid_until;
    assert.ok(new Date(afterGrant) - new Date(before) > 27 * 86_400_000, 'a month added');
    assert.equal((await q1('SELECT public.goal_guarantee_settle($1::date) AS g', [SEED_ANCHOR])).g.length, 1, 'judged once');
    // the operator's reach rate
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    const k = (await q1('SELECT public.operator_goal_kpi() AS k')).k;
    assert.ok(k.judged >= 1 && k.granted >= 1);
  });
  await asClaims(db, ownerOf(A), async () => {
    const start = addDays(SEED_ANCHOR, -95), end = addDays(SEED_ANCHOR, -15);
    await asSuper(async () => {
      await db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
        VALUES ($1, 3, $2, $3, 1e11, 1, 1, '{"committed": 99000000000}')`, [A, start, end]);
      // one decision waited for the owner past the period's end
      await db.query(`INSERT INTO public.smart_suggestions SELECT (jsonb_populate_record(NULL::public.smart_suggestions,
          to_jsonb(s) || jsonb_build_object('id', gen_random_uuid(), 'idempotency_key', 'late-' || gen_random_uuid(), 'status', 'pending_approval', 'created_at', $2::date + 1, 'approved_at', NULL))).*
        FROM public.smart_suggestions s WHERE s.seller_id = $1 LIMIT 1`, [A, start]);
    });
    const [g] = (await q1('SELECT public.goal_guarantee_settle($1::date) AS g', [SEED_ANCHOR])).g;
    assert.deepEqual([g.status, g.months, g.evidence.decisions_late], ['not_eligible', 0, 1]);
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.goal_guarantee_settle($1::date)', [SEED_ANCHOR], '42501');
    await expectSqlError(db, 'SELECT public.operator_set_goal_guarantee(2)', [], '42501');
  });
});

test('0194: the operator\'s thresholds drive every computation; the same defaults; ranges checked; operator only', async () => {
  const d = (await q1('SELECT to_jsonb(s) - \'id\' - \'updated_at\' - \'gap_days\' - \'cash_over_pct\' - \'new_store_pct\' AS s FROM public.goal_settings s')).s;
  assert.deepEqual(d, { margin_pct: 10, coverage: 1.5, fail_pct: 10, start_day: 7, urgent_days: 2, decision_days: 3 });
  await asClaims(db, ownerOf(A), async () => {
    const before = await proposal(3);
    assert.deepEqual([before.margin_pct, Number(before.coverage_rule), before.commit_fail_pct], [10, 1.5, 10]);
    await expectSqlError(db, `SELECT public.operator_set_goal_settings('{"margin_pct": 20}')`, [], '42501');
    await asSuper(() => db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]));
    await expectSqlError(db, `SELECT public.operator_set_goal_settings('{"margin_pct": 80}')`, [], '22023');
    await db.query(`SELECT public.operator_set_goal_settings('{"margin_pct": 20, "fail_pct": 25, "start_day": 5, "urgent_days": 1}')`);
    const after = await proposal(3);
    assert.deepEqual([after.margin_pct, after.commit_fail_pct], [20, 25]);
    assert.ok(Number(after.committed) >= Number(before.committed), 'allowing more misses never lowers the committed goal');
    // the supporter's task: the line and the urgency follow
    const start = addDays(SEED_ANCHOR, -6), end = addDays(SEED_ANCHOR, 23);
    await asSuper(() => db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
      VALUES ($1, 1, $2, $3, 1e11, 1, 1, '{}')`, [A, start, end]));
    const t = (await q1('SELECT public.support_tasks($1::date) AS r', [SEED_ANCHOR])).r.tasks.find((x) => x.key === 'goal_behind');
    assert.ok(t, 'from day 5 now');
    assert.match(t.why, /20٪ حاشیه/);
    assert.match(t.title, /فوری: 1 روز/);
    assert.equal(Number((await q1('SELECT public.goal_recovery_brief($1::date) AS r', [SEED_ANCHOR])).r.margin_pct), 20);
    assert.equal(Number((await asSuper(() => q1("SELECT count(*) AS n FROM public.operator_audit WHERE action = 'goal_settings.set'"))).n), 1);
  });
});
