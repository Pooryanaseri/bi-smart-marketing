// Migration 0187: «میز پشتیبان» — each store's tasks from its own data (daily only when a signal holds, weekly from
// Saturday; «همراه» adds the work the supporter does), done once per period with minutes and a note, the supporter's
// stores and switching between them. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { toFaDigits } from '../src/lib/digits.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const as = async (claims, fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(claims)]);
  try { return await fn(); } finally { await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]); }
};
const tasks = async (asOf = SEED_ANCHOR) => (await q1('SELECT public.support_tasks($1::date) AS r', [asOf])).r;
const keys = (r) => r.tasks.map((t) => t.key);
const addDays = (d, n) => { const x = new Date(`${d}T00:00:00Z`); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };

test('the week starts on Saturday; Persian digits for the database\'s text', async () => {
  assert.equal((await q1("SELECT app.week_start('2026-11-14'::date)::text AS w")).w, '2026-11-14');   // a Saturday
  assert.equal((await q1("SELECT app.week_start('2026-11-20'::date)::text AS w")).w, '2026-11-14');   // the Friday after
  assert.equal(toFaDigits('سود 1,250,000 تومان (85٪)'), 'سود ۱٬۲۵۰٬۰۰۰ تومان (۸۵٪)');
});

test('tasks from the store\'s data, with their numbers; «همراه» (or no subscription) adds the supporter\'s work; «پایه» watches', async () => {
  await asClaims(db, ownerOf(A), async () => {
    let r = await tasks();
    assert.equal(r.full, true, 'a store the operator runs counts as «همراه»');
    assert.ok(['tools_review', 'data_entry', 'campaign_draft', 'review_call'].every((k) => keys(r).includes(k)));
    assert.ok(r.tasks.every((t) => t.title && t.why && t.action && t.link && t.period));
    // daily tasks come first; weekly ones carry the week's Saturday
    assert.ok(r.tasks.filter((t) => t.kind === 'weekly').every((t) => t.period === r.week));
    // no sale for days after sales: «فروشی ثبت نشده»
    r = await tasks(addDays(SEED_ANCHOR, 5));
    const ns = r.tasks.find((t) => t.key === 'no_sales');
    assert.ok(ns, 'no sale in the 5 days after the sample data');
    assert.match(ns.why, /روز پیش/);
    // a goal far ahead of the store: «عقب‌تر از برنامه هدف سود»
    await asSuper(() => db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
      VALUES ($1, 1, $2::date - 14, $2::date + 15, 1e11, 1, 1, '{}')`, [A, SEED_ANCHOR]));
    r = await tasks();
    const gb = r.tasks.find((t) => t.key === 'goal_behind');
    assert.ok(gb && r.tasks.indexOf(gb) < r.tasks.findIndex((t) => t.kind === 'weekly'));
    assert.ok(keys(r).includes('goal_report'));
    // on «پایه» the supporter watches: none of the work the supporter would do
    await asSuper(() => db.query(`INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES ($1, 'base', now() + interval '5 days')
      ON CONFLICT (seller_id) DO UPDATE SET plan_key = 'base', trial_ends_at = now() + interval '5 days', paid_until = NULL`, [A]));
    r = await tasks();
    assert.equal(r.full, false);
    assert.ok(!keys(r).some((k) => ['data_entry', 'campaign_draft', 'review_call'].includes(k)));
    assert.ok(keys(r).includes('renewal'), 'the subscription ends in 5 days');
  });
});

test('a supervising supporter marks tasks done (once a period); the owner sees the week; staff neither', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asSuper(() => db.query(`INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at) VALUES ($1, 'base', now() + interval '30 days')
      ON CONFLICT (seller_id) DO UPDATE SET plan_key = 'base'`, [A]));
    const user = (await q1("SELECT public.team_invite('09120000190', 'support') AS u")).u;
    const sup = { sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' };
    await as(sup, async () => {
      const r = await tasks();
      const t = r.tasks.find((x) => x.key === 'tools_review');
      await db.query('SELECT public.support_task_done($1, $2::date, 20, $3)', [t.key, t.period, 'با مالک تلفنی صحبت شد']);
      await db.query('SELECT public.support_task_done($1, $2::date, 99, NULL)', [t.key, t.period]);   // once
      const again = (await tasks()).tasks.find((x) => x.key === 'tools_review');
      assert.deepEqual([again.done.minutes, again.done.note], [20, 'با مالک تلفنی صحبت شد']);
      await expectSqlError(db, "SELECT public.support_task_done('x', $1::date, 10, NULL)", [SEED_ANCHOR], '22023');
      assert.deepEqual((await db.query('SELECT name FROM public.my_support_stores()')).rows.map((x) => x.name).length, 1);
    });
    const w = (await q1("SELECT public.support_week_summary((now() AT TIME ZONE 'Asia/Tehran')::date) AS w")).w;
    assert.deepEqual([Number(w.tasks), Number(w.minutes)], [1, 20]);
  });
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.support_tasks($1::date)', [SEED_ANCHOR], '42501');
    await expectSqlError(db, "SELECT public.support_task_done('tools_review', $1::date, 5, NULL)", [SEED_ANCHOR], '42501');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.support_task_log')).n, 0);
  });
});

test('switching stores: only to the user\'s own active memberships', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const user = (await q1("SELECT public.team_invite('09120000191', 'support') AS u")).u;
    await as({ ...ownerOf(B) }, async () => { await db.query("SELECT public.team_invite('09120000191', 'support')"); });
    await as({ sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' }, async () => {
      assert.equal((await db.query('SELECT * FROM public.my_support_stores()')).rows.length, 2);
      await db.query('SELECT public.switch_store($1)', [B]);
      await expectSqlError(db, 'SELECT public.switch_store($1)', [seedUuid('seller:none')], '42501');
    });
    const d = await asSuper(() => db.query('SELECT seller_id FROM public.seller_members WHERE user_id = $1 AND is_default', [user]));
    assert.deepEqual(d.rows.map((x) => x.seller_id), [B]);
  });
});
