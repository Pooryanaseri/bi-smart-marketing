// Migration 0140: «هدف سود این ماه» — a monthly net-profit goal from the store's own numbers, and the way there.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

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
    const p = await q1('SELECT public.goal_proposal($1, $2, $3) AS r', [...M, day(0)]);
    assert.equal(Number(p.baseline), Math.round(Number(p.profit_90) / 3));
    assert.equal(p.months.length, 3);
    assert.deepEqual(p.levers.map((l) => l.key).sort(), ['calls', 'till', 'winback']);
    for (const l of p.levers) {
      assert.ok(['measured', 'observed', 'assumed', 'none'].includes(l.basis), l.basis);
      assert.ok(Number(l.monthly) >= 0);
    }
    const monthly = p.levers.map((l) => Number(l.monthly));
    assert.deepEqual(monthly, [...monthly].sort((a, b) => b - a), 'ranked by profit');
    assert.equal(Number(p.levers_total), monthly.reduce((a, v) => a + v, 0));
    assert.ok(Number(p.extra) <= Number(p.cap));
    assert.equal(Number(p.proposed), Math.round((Number(p.baseline) + Number(p.extra)) / 1e5) * 1e5);
    assert.ok(Number(p.dead_stock.cash) >= 0);
    await expectSqlError(db, 'SELECT public.goal_proposal($1, $2, $3)', [M[1], M[0], day(0)], '22023');
  });
});

test('only the owner sets a goal, for this or next month, with a positive amount; a stretch is flagged', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.set_profit_goal($1, $2, $3, 1000000)', [...M, day(0)], '42501'));
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.set_profit_goal($1, $2, $3, 0)', [...M, day(0)], '22023');
    await expectSqlError(db, 'SELECT public.set_profit_goal($1, $2, $3, 1000000)', [day(-100), day(-71), day(-80)], '22023');   // long past
    await expectSqlError(db, 'SELECT public.set_profit_goal($1, $2, $3, 1000000)', [day(0), day(3), day(0)], '22023');       // not a month
    await expectSqlError(db, 'SELECT public.set_profit_goal($1, $2, $3, 1000000)', [...M, day(30)], '22023');            // date outside the month
    const p = await q1('SELECT public.goal_proposal($1, $2, $3) AS r', [...M, day(0)]);
    const ok = await q1('SELECT public.set_profit_goal($1, $2, $3, $4) AS r', [...M, day(0), p.proposed]);
    assert.equal(ok.too_high, false);
    assert.equal(Number(ok.proposed), Number(p.proposed));
    const hi = await q1('SELECT public.set_profit_goal($1, $2, $3, $4) AS r', [...M, day(0), Number(p.baseline) * 2]);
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
    const none = await q1('SELECT public.goal_status($1, $2, $3) AS r', [...M, day(0)]);
    if (!none.goal) assert.equal(none.state, 'none');
    await db.query('SELECT public.set_profit_goal($1, $2, $3, 1e9)', [...M, day(0)]);
    await asRole(db, 'app_definer', () => db.query(
      "INSERT INTO public.profit_goals (seller_id, month_start, month_end, target_profit, baseline, proposal) VALUES ($1, $2, $3, 1000, 1000, '{}')",
      [A, day(-35), day(-6)]));
    const s = await q1('SELECT public.goal_status($1, $2, $3) AS r', [...M, day(0)]);
    assert.equal(s.days_total, 30);
    assert.equal(s.days_elapsed, 6);
    assert.equal(s.days_left, 24);
    assert.equal(Number(s.pace), Math.round(1e9 * 6 / 30));
    assert.equal(Number(s.projection), Math.round(Number(s.profit_so_far) / 6 * 30));
    assert.equal(s.state, 'behind');
    assert.equal(Number(s.per_day_needed), Math.round((1e9 - Number(s.profit_so_far)) / 24 / 1000) * 1000);
    assert.ok(s.proposal.levers);
    assert.equal(s.history.length, 1);
    assert.equal(Number(s.history[0].target), 1000);
    const valid = await q1(`SELECT coalesce(sum(net_profit), 0) AS r FROM public.v_valid_invoices WHERE status = 'completed'
      AND purchased_at >= app.day_start($1) AND purchased_at < app.day_start($2::date + 1)`, [day(-35), day(-6)]);
    assert.equal(Number(s.history[0].actual), Number(valid), 'actual = valid invoices only (GR-08)');
    await db.query('SELECT public.set_profit_goal($1, $2, $3, 1)', [...M, day(0)]);
    assert.equal((await q1('SELECT public.goal_status($1, $2, $3) AS r', [...M, day(0)])).state, Number(s.profit_so_far) >= 1 ? 'reached' : 'ahead');   // pace rounds to 0
  });
});

test('goals are per store', async () => {
  await asClaims(db, ownerOf(A), () => db.query('SELECT public.set_profit_goal($1, $2, $3, 5000000)', [...M, day(0)]).then(async () => {
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    const s = await q1('SELECT public.goal_status($1, $2, $3) AS r', [...M, day(0)]);
    assert.equal(s.goal, null);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.profit_goals')).rows[0].n, 0);
  }));
});
