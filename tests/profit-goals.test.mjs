// Migrations 0140/0141: «هدف سود» — net-profit goals for 1/3/6/12 months from the store's own numbers, and the way there.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { recentProfitFixture, asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const iso = (d) => d.toISOString().slice(0, 10);
const day = (n) => iso(new Date(Date.now() + n * 86400000));
const M = [day(-5), day(24)];   // a 30-day month around today, as the app's Jalali month is
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0].r;

test('the proposal: 90-day baseline + levers with their basis, extra capped at 30%, rounded to 100,000', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await recentProfitFixture(db,A);
    const p = await q1('SELECT public.goal_proposal($1, $2, $3) AS r', [...M, day(0)]);
    assert.equal(Number(p.run_rate), Math.round(Number(p.profit_90) / 90 * 30));
    assert.ok(Math.abs(Number(p.baseline) - Number(p.run_rate) * Number(p.season_index)) <= Number(p.run_rate) * 0.001, 'baseline = run rate x season');
    assert.ok(Number(p.season_index) >= 0.5 && Number(p.season_index) <= 2);
    assert.equal(p.months.length, 3);
    assert.deepEqual(p.levers.map((l) => l.key).sort(), ['acquisition', 'bundles', 'calls', 'campaigns', 'carts', 'costs', 'inquiries', 'leaks', 'markdown', 'preorders', 'price', 'replenish', 'stockouts', 'till', 'wholesale', 'winback']);
    for (const l of p.levers) {
      assert.ok(['measured', 'observed', 'estimated', 'assumed', 'none'].includes(l.basis), l.basis);
      if (l.basis === 'none') assert.equal(Number(l.monthly) + Number(l.once ?? 0), 0, `${l.key} counts nothing without data`);
      assert.ok(Number(l.monthly) >= 0);
    }
    const value = p.levers.map((l) => Number(l.monthly) + Number(l.once ?? 0));
    assert.deepEqual(value, [...value].sort((a, b) => b - a), 'ranked by profit');
    const monthly = p.levers.reduce((a, l) => a + Number(l.monthly), 0), once = p.levers.reduce((a, l) => a + Number(l.once ?? 0), 0);
    assert.equal(Number(p.potential_total), monthly + once, 'one month: the tools\' full potential, monthly + one-offs');
    // 0176: the goal counts each tool by its evidence (1 / 0.5 / 0.25), nothing of a tool not used in 90 days
    const W = { measured: 1, observed: 0.5, estimated: 0.5, assumed: 0.25, none: 0 };
    for (const l of p.levers) {
      // 0177: discount by realized performance when a prior promise is available.
      const ratio = Number(l.realized_ratio ?? 1);
      assert.ok(ratio >= 0 && ratio <= 1, `${l.key} realized ratio`);
      const w = l.unused ? 0 : W[l.basis] * ratio;
      assert.equal(Number(l.weight), w, `${l.key} weight`);
      assert.equal(Number(l.counted_monthly), Math.round(Number(l.monthly) * Math.round(w * 4000) / 4000), `${l.key} counted`);
    }
    const counted = p.levers.reduce((a, l) => a + Number(l.counted_monthly) + Number(l.counted_once), 0);
    assert.equal(Number(p.levers_total), counted, 'one month: what the goal counts');
    assert.ok(Number(p.levers_total) <= Number(p.potential_total));
    assert.ok(Number(p.extra) <= Number(p.cap));
    const raw = Number(p.baseline) + Number(p.extra);
    const rounded = Math.max(100000, Math.round(raw / 1e5) * 1e5);
    assert.equal(Number(p.proposed), rounded > 1.5 * Number(p.baseline) ? raw : rounded);
    assert.equal(Number(p.growth_pct), Math.round((Number(p.proposed) / Number(p.baseline) - 1) * 1000) / 10);
    assert.ok(Number(p.dead_stock.cash) >= 0);
    await expectSqlError(db, 'SELECT public.goal_proposal($1, $2, $3)', [M[1], M[0], day(0)], '22023');
  });
});

test('only the owner sets a goal, for this or next month, with a positive amount; a stretch is flagged', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.set_profit_goal(1, $1, $2, $3, 1000000)', [...M, day(0)], '42501'));
  await asClaims(db, ownerOf(A), async () => {
    await recentProfitFixture(db,A);
    await expectSqlError(db, 'SELECT public.set_profit_goal(1, $1, $2, $3, 0)', [...M, day(0)], '22023');
    await expectSqlError(db, 'SELECT public.set_profit_goal(1, $1, $2, $3, 1000000)', [day(-100), day(-71), day(-80)], '22023');   // long past
    await expectSqlError(db, 'SELECT public.set_profit_goal(1, $1, $2, $3, 1000000)', [day(0), day(3), day(0)], '22023');       // not a month
    await expectSqlError(db, 'SELECT public.set_profit_goal(1, $1, $2, $3, 1000000)', [...M, day(30)], '22023');            // date outside the month
    const p = await q1('SELECT public.goal_proposal($1, $2, $3) AS r', [...M, day(0)]);
    const ok = await q1('SELECT public.set_profit_goal(1, $1, $2, $3, $4) AS r', [...M, day(0), p.proposed]);
    assert.equal(ok.too_high, false);
    assert.equal(Number(ok.proposed), Number(p.proposed));
    const hi = await q1('SELECT public.set_profit_goal(1, $1, $2, $3, $4) AS r', [...M, day(0), Number(p.baseline) * 2]);
    assert.equal(hi.too_high, true);
    const rows = (await db.query('SELECT target_profit, proposal FROM public.profit_goals WHERE month_start = $1', [M[0]])).rows;
    assert.equal(rows.length, 1, 'one goal per month (updated, not duplicated)');
    assert.equal(Number(rows[0].target_profit), Math.round(Number(p.baseline) * 2));
    assert.ok(rows[0].proposal.levers, 'the evidence is kept');
    // writes only through the function
    await expectSqlError(db, 'UPDATE public.profit_goals SET target_profit = 1', [], '42501');
  });
});

test('status: profit so far, pace, projection, what is needed per day, and past goals against what happened', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const none = await q1('SELECT public.goal_status(1, $1, $2, $3) AS r', [...M, day(0)]);
    if (!none.goal) assert.equal(none.state, 'none');
    await db.query('SELECT public.set_profit_goal(1, $1, $2, $3, 1e9)', [...M, day(0)]);
    await asRole(db, 'app_definer', () => db.query(
      "INSERT INTO public.profit_goals (seller_id, month_start, month_end, target_profit, baseline, proposal) VALUES ($1, $2, $3, 1000, 1000, '{}')",
      [A, day(-35), day(-6)]));
    const s = await q1('SELECT public.goal_status(1, $1, $2, $3) AS r', [...M, day(0)]);
    assert.equal(s.days_total, 30);
    assert.equal(s.days_elapsed, 6);
    assert.equal(s.days_left, 24);
    assert.equal(Number(s.pace), Math.round(1e9 * 6 / 30));
    assert.equal(Number(s.projection), Math.round(Number(s.profit_so_far) / 6 * 30));
    assert.equal(s.state, 'behind');
    assert.equal(Number(s.per_day_needed), Math.round((1e9 - Number(s.profit_so_far)) / 24 / 1000) * 1000);
    assert.equal(Number(s.time_pct), 20);
    assert.equal(Number(s.achieved_pct), Math.round(Number(s.profit_so_far) / 1e9 * 1000) / 10);
    assert.ok(s.proposal.levers);
    assert.equal(s.history.length, 1);
    assert.equal(Number(s.history[0].target), 1000);
    const valid = await q1(`SELECT coalesce(sum(net_profit), 0) AS r FROM public.v_valid_invoices WHERE status = 'completed'
      AND purchased_at >= app.day_start($1) AND purchased_at < app.day_start($2::date + 1)`, [day(-35), day(-6)]);
    assert.equal(Number(s.history[0].actual), Number(valid), 'actual = valid invoices only (GR-08)');
    await db.query('SELECT public.set_profit_goal(1, $1, $2, $3, 1)', [...M, day(0)]);
    assert.equal((await q1('SELECT public.goal_status(1, $1, $2, $3) AS r', [...M, day(0)])).state, Number(s.profit_so_far) >= 1 ? 'reached' : 'ahead');   // pace rounds to 0
  });
});

test('goals are per store', async () => {
  await asClaims(db, ownerOf(A), () => db.query('SELECT public.set_profit_goal(1, $1, $2, $3, 5000000)', [...M, day(0)]).then(async () => {
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    const s = await q1('SELECT public.goal_status(1, $1, $2, $3) AS r', [...M, day(0)]);
    assert.equal(s.goal, null);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.profit_goals')).rows[0].n, 0);
  }));
});

const plus = (iso0, n) => iso(new Date(Date.parse(iso0) + n * 86400000));
test('3, 6 and 12 months: own goal per horizon, months x levers capped, growth and achievement in %', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await recentProfitFixture(db,A);
    const periods = [1, 3, 6, 12].map((h) => ({ horizon: h, start: M[0], end: plus(M[0], Math.round(h * 30.4) - 1) }));
    const plan = await q1('SELECT public.goal_plan($1, $2) AS r', [day(0), JSON.stringify(periods)]);
    assert.equal(plan.periods.length, 4);
    const [m1, m3, , m12] = plan.periods.map((x) => x.proposal);
    assert.equal(m3.horizon_months, 3);
    assert.equal(Number(m3.levers_total), Number(m3.counted_monthly_total) * 3 + Number(m3.counted_once_total));
    assert.equal(Number(m3.potential_total), Number(m3.monthly_total) * 3 + Number(m3.once_total));
    assert.ok(Number(m12.extra) <= Number(m12.cap));
    assert.ok(Number(m12.run_rate) > Number(m1.run_rate) * 11, 'a year runs ~12 months');
    // a 3-month goal sits next to the monthly one, neither replaces the other
    await db.query('SELECT public.set_profit_goal(1, $1, $2, $3, 1e7)', [...M, day(0)]);
    const g3 = await q1('SELECT public.set_profit_goal(3, $1, $2, $3, $4) AS r', [periods[1].start, periods[1].end, day(0), Number(m3.baseline) * 1.2]);
    assert.ok(Math.abs(Number(g3.growth_pct) - 20) <= 0.1, `${g3.growth_pct}`);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.profit_goals')).rows[0].n, 2);
    const s3 = await q1('SELECT public.goal_status(3, $1, $2, $3) AS r', [periods[1].start, periods[1].end, day(0)]);
    assert.equal(Number(s3.goal.target), Math.round(Number(m3.baseline) * 1.2));
    assert.equal(Number(s3.time_pct), Math.round(6 * 100 / s3.days_total));
    assert.equal(Number(s3.projected_pct), Math.round(Number(s3.projection) / Number(s3.goal.target) * 100));
    // the period's length must match its horizon
    await expectSqlError(db, 'SELECT public.set_profit_goal(6, $1, $2, $3, 1e7)', [...M, day(0)], '22023');
    await expectSqlError(db, 'SELECT public.set_profit_goal(2, $1, $2, $3, 1e7)', [...M, day(0)], '22023');
  });
});
test('rounding to 100k cannot turn a small positive recommendation into a stretch', async()=>{
 await asClaims(db,ownerOf(A),async()=>{
 const p=await q1(`select public.goal_period_proposal($1,$2,$3,'{"profit_90":30000,"monthly_total":0,"once_total":0}'::jsonb) as r`,[...M,day(0)]);
 assert.ok(p.baseline>0 && p.baseline<66667);
 assert.equal(p.proposed,p.baseline);
 });
});
