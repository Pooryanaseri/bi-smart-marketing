import { provisionCoach } from './helpers.mjs';
// Migration 0196: what the goal still missed — sales recorded in full (open days without an invoice, cash counted over
// the books; the guarantee needs it, the supporter is told), a cost tool («خرید ارزان‌تر»: the last purchase against
// another supplier's lower price), profit after the store's costs, and a young store's cautious committed goal.
// Each by its stated formula against the database; rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const addDays = (d, n) => { const x = new Date(`${d}T00:00:00Z`); x.setUTCDate(x.getUTCDate() + n); return x.toISOString().slice(0, 10); };
const key = () => `t196-${randomUUID()}`;
/** A supporter of store A, with the owner's permission to enter data. */
async function supporter() {
  const user = await provisionCoach(db,'09120000196');
  return { sub: user, role: 'authenticated', seller_id: A, seller_role: 'support' };
}
const check = async (from, to) => (await q1('SELECT app.recording_check($1::date, $2::date) AS r', [from, to])).r;

test('recording: a busy day (3+ invoices on that weekday over the 8 weeks before) without an invoice is silent; a quiet one never; a holiday not; cash over the books counts', async () => {
  const d = (await q1('SELECT to_jsonb(s) - \'id\' - \'updated_at\' AS s FROM public.goal_settings s')).s;
  assert.deepEqual([d.gap_days, Number(d.cash_over_pct), d.new_store_pct], [2, 1, 20], 'the defaults');
  await asClaims(db, ownerOf(A), async () => {
    const from = addDays(SEED_ANCHOR, -27), to = SEED_ANCHOR, day = addDays(SEED_ANCHOR, -3);
    const r0 = await check(from, to);
    assert.equal(r0.allowed, Math.floor(2 * 28 / 30));
    // the seed store sells about once a day: a day with none is chance, never silent
    assert.equal(r0.silent_n, 0);
    // the same weekday made busy: 3 invoices on each of the 8 weeks before; the day itself left empty (its invoices
    // cancelled: a cancelled invoice is not a recorded sale, GR-08)
    await asSuper(async () => {
      for (let k = 1; k <= 8; k++) for (let j = 0; j < 3; j++) {
        await db.query(`INSERT INTO public.invoices SELECT (jsonb_populate_record(NULL::public.invoices, to_jsonb(i) || jsonb_build_object(
            'id', gen_random_uuid(), 'order_number', 't196-' || gen_random_uuid(), 'purchased_at', app.day_start($2::date) + interval '12 hours'))).*
          FROM public.invoices i WHERE i.seller_id = $1 AND i.status = 'completed' ORDER BY i.id LIMIT 1`, [A, addDays(day, -7 * k)]);
      }
      await db.query(`UPDATE public.invoices SET status = 'cancelled' WHERE seller_id = $1
        AND purchased_at >= app.day_start($2::date) AND purchased_at < app.day_start($2::date + 1)`, [A, day]);
    });
    const r1 = await check(from, to);
    assert.deepEqual(r1.silent_days, [day]);
    assert.equal(r1.complete, true, 'one silent day is within the allowance');
    // the store's own holiday that day: not expected busy
    await asSuper(() => db.query("INSERT INTO public.events_calendar (seller_id, title, event_date, type) VALUES ($1, 'تعطیل', $2, 'holiday')", [A, day]));
    const r2 = await check(from, to);
    assert.deepEqual([r2.silent_n, r2.busy_days], [0, r1.busy_days - 1]);
    // cash counted over the books beyond 1% of the period's sales: not in full
    assert.equal(r2.cash_over_found, false);
    await db.query('SELECT public.acc_init()');
    await asSuper(() => db.query(`INSERT INTO public.acc_cash_closes (seller_id, account_id, close_date, book_balance, counted, difference)
      SELECT $1, a.id, $2, 0, $3, $3 FROM public.acc_accounts a WHERE a.seller_id = $1 AND a.kind = 'cash' LIMIT 1`, [A, to, Number(r2.cash_limit) + 1000]));
    const r3 = await check(from, to);
    assert.deepEqual([r3.cash_over_found, r3.complete, Number(r3.cash_over)], [true, false, Number(r2.cash_limit) + 1000]);
  });
});

test('recording: the supporter is told yes/no about the cash, never the amount; the daily task names both signals', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const sup = await supporter();
    const from = addDays(SEED_ANCHOR, -14), to = addDays(SEED_ANCHOR, -1);
    await asSuper(() => db.query(`INSERT INTO public.acc_cash_closes (seller_id, account_id, close_date, book_balance, counted, difference)
      SELECT $1, a.id, $2, 0, 9e9, 9e9 FROM public.acc_accounts a WHERE a.seller_id = $1 AND a.kind = 'cash' LIMIT 1`, [A, to]));
    await asClaims(db, sup, async () => {
      const r = await check(from, to);
      assert.deepEqual([r.cash_over_found, r.cash_over, r.cash_limit], [true, null, null]);
      const t = (await q1('SELECT public.support_tasks($1::date) AS r', [SEED_ANCHOR])).r.tasks.find((x) => x.key === 'recording_gap');
      assert.ok(t, 'the supporter\'s daily task');
      assert.equal(t.priority, 1);
      assert.match(t.why, /شمارش صندوق بیشتر از دفتر/);
      assert.match(t.why, /فقط با فروش ثبت‌شده/);
    });
  });
});

test('the guarantee: a missed goal with sales recorded in part is not a free month; the evidence says why', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const start = addDays(SEED_ANCHOR, -95), end = addDays(SEED_ANCHOR, -15);
    await asSuper(async () => {
      // Backdate demo decisions before subscription activates mandatory coach review.
      await db.query(`INSERT INTO public.profit_goals (seller_id, horizon_months, month_start, month_end, target_profit, baseline, proposed, proposal)
        VALUES ($1, 3, $2, $3, 1e11, 1, 1, '{"committed": 99000000000}')`, [A, start, end]);
      for (const t of ['smart_suggestions', 'campaigns', 'bundle_offers']) await db.query(`UPDATE public.${t} SET created_at = $2::date - 400 WHERE seller_id = $1`, [A, SEED_ANCHOR]);
      await db.query(`INSERT INTO public.acc_cash_closes (seller_id, account_id, close_date, book_balance, counted, difference)
        SELECT $1, a.id, $2, 0, 9e9, 9e9 FROM public.acc_accounts a WHERE a.seller_id = $1 AND a.kind = 'cash' LIMIT 1`, [A, addDays(start, 10)]);
      await db.query(`INSERT INTO public.subscriptions (seller_id, plan_key, trial_ends_at, paid_until) VALUES ($1, 'base', now(), now() + interval '20 days')
        ON CONFLICT (seller_id) DO UPDATE SET paid_until = now() + interval '20 days'`, [A]);
    });
    const before = String((await q1('SELECT paid_until FROM public.subscriptions')).paid_until);
    const [g] = (await q1('SELECT public.goal_guarantee_settle($1::date) AS g', [SEED_ANCHOR])).g;
    assert.deepEqual([g.status, g.months, g.evidence.decisions_late], ['not_eligible', 0, 0]);
    assert.equal(g.evidence.recording.complete, false);
    assert.match(g.evidence.reason, /not recorded in full/);
    assert.equal(String((await q1('SELECT paid_until FROM public.subscriptions')).paid_until), before, 'nothing extended');
  });
});

test('buy cheaper: (last cost − another supplier\'s lower cost) × units a month, half counted as «assumed»; one remedy per product', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    // a product sold in the 90 days, and how many a month
    const pr = await q1(`SELECT it.product_id AS id, sum(it.quantity) / 3.0 AS units, max(p.cost_price) AS cost FROM public.invoice_items it
      JOIN public.v_valid_invoices i ON i.id = it.invoice_id AND i.status = 'completed' JOIN public.products p ON p.id = it.product_id AND p.is_active
      WHERE i.purchased_at >= app.day_start($1::date - 89) AND i.purchased_at < app.day_start($1::date + 1) AND p.cost_price > 0
      GROUP BY 1 ORDER BY 2 DESC, 1 LIMIT 1`, [SEED_ANCHOR]);
    const low = Math.round(Number(pr.cost)), high = Math.round(Number(pr.cost) * 1.2);
    const before = (await q1('SELECT public.goal_levers($1::date) AS l', [SEED_ANCHOR])).l;
    const s1 = (await q1("SELECT public.acc_create_supplier('پخش الف', '09120000001') AS id")).id;
    const s2 = (await q1("SELECT public.acc_create_supplier('پخش ب', '09120000002') AS id")).id;
    const cash = (await q1("SELECT id FROM public.acc_accounts WHERE kind = 'cash' LIMIT 1")).id;
    const buy = (sup, cost, date) => db.query('SELECT public.acc_purchase($1)', [{ idempotency_key: key(), supplier_id: sup, date,
      items: [{ product_id: pr.id, quantity: 5, unit_cost: cost }], payments: [{ account_id: cash, amount: 5 * cost }] }]);
    await buy(s2, low, addDays(SEED_ANCHOR, -60));
    await buy(s1, high, addDays(SEED_ANCHOR, -5));
    const s = (await q1('SELECT public.purchase_savings($1::date) AS s', [SEED_ANCHOR])).s;
    const item = s.items.find((x) => Number(x.last_cost) === high);
    assert.ok(item, 'listed');
    assert.deepEqual([item.best_supplier, item.last_supplier, Number(item.best_cost)], ['پخش ب', 'پخش الف', low]);
    assert.equal(Number(item.monthly), Math.round((high - low) * Number(pr.units)));
    // the product would also be a leak («price behind cost»): its replacement cost well over the cost on the books
    await asSuper(() => db.query('UPDATE public.products SET replacement_cost = cost_price * 1.5 WHERE id = $1', [pr.id]));
    const l = (await q1('SELECT public.goal_levers($1::date) AS l', [SEED_ANCHOR])).l;
    const c = l.levers.find((x) => x.key === 'costs');
    // one remedy per product, buying cheaper first: the whole list is this tool's; the price tool leaves those products out
    const gaps = (await db.query('SELECT product_id, monthly FROM app.purchase_gaps($1::date)', [SEED_ANCHOR])).rows;
    assert.deepEqual([c.basis, c.products, Number(c.gap)], ['assumed', gaps.length, gaps.reduce((t, x) => t + Number(x.monthly), 0)]);
    assert.ok(gaps.some((x) => x.product_id === pr.id));
    assert.equal(Number(c.monthly), Math.round(Number(c.gap) * 0.5));
    assert.equal(Number(c.counted_monthly), Math.round(Number(c.monthly) * 0.25), '«assumed»: a quarter of it in the goal');
    const priced = (await db.query('SELECT product_id FROM public.price_increase_suggestions($1::date) WHERE delta_np_per_week > 0', [SEED_ANCHOR])).rows.map((x) => x.product_id);
    assert.equal(l.levers.find((x) => x.key === 'price').products, priced.filter((id) => !gaps.some((x) => x.product_id === id)).length, 'not raised in price as well');
    assert.equal(l.levers.find((x) => x.key === 'leaks').stale_products, 0, 'counted once: by «buy cheaper», not again as a leak');
    // the supporter: the products and the sums, never the suppliers or their prices
    const sup = await supporter();
    await asClaims(db, sup, async () => {
      const t = (await q1('SELECT public.purchase_savings($1::date) AS s', [SEED_ANCHOR])).s;
      assert.equal(t.owner_only_details, true);
      assert.equal(Number(t.monthly), Number(s.monthly));
      assert.ok(t.items.every((x) => !('best_supplier' in x) && !('last_cost' in x)));
      assert.equal(Number((await q1('SELECT public.goal_levers($1::date) AS l', [SEED_ANCHOR])).l.levers.find((x) => x.key === 'costs').monthly), Number(c.monthly),
        'the same goal for the owner and the supporter');
    });
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.purchase_savings($1::date)', [SEED_ANCHOR], '42501'));
});

test('profit after costs: the books\' expenses in the same days (cost of goods left out) for the owner, fixed costs prorated otherwise; what rose', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const start = addDays(SEED_ANCHOR, -20), end = addDays(SEED_ANCHOR, 69);
    const none = (await q1('SELECT public.goal_costs($1::date, $2::date, $3::date) AS c', [start, end, SEED_ANCHOR])).c;
    assert.equal(none.days, 21);
    assert.equal(none.source, 'none');
    await db.query('SELECT public.set_fixed_costs(30440000)');
    const fixed = (await q1('SELECT public.goal_costs($1::date, $2::date, $3::date) AS c', [start, end, SEED_ANCHOR])).c;
    assert.deepEqual([fixed.source, Number(fixed.expenses), Number(fixed.after)], ['fixed', 21000000, Number(fixed.profit) - 21000000]);
    assert.equal(Number(fixed.period_expenses), 90000000);
    // the books: rent before (90 days, 1,000,000 a month) and now (6,000,000 in 21 days)
    await db.query('SELECT public.acc_init()');
    const cash = (await q1("SELECT id FROM public.acc_accounts WHERE kind = 'cash' LIMIT 1")).id;
    const exp = (await q1("SELECT id, name FROM public.acc_accounts WHERE kind = 'expense' ORDER BY code LIMIT 1"));
    const spend = (amount, date) => db.query('SELECT public.acc_expense($1)', [{ idempotency_key: key(), account_id: exp.id, amount, paid_from: cash, date }]);
    for (const d of [-80, -50, -21]) await spend(1000000, addDays(start, d));
    await spend(6000000, addDays(start, 3));
    const books = (await q1('SELECT public.goal_costs($1::date, $2::date, $3::date) AS c', [start, end, SEED_ANCHOR])).c;
    assert.deepEqual([books.source, Number(books.expenses)], ['books', 6000000]);
    assert.equal(Number(books.after), Number(books.profit) - 6000000);
    assert.equal(Number(books.period_expenses), Math.round(6000000 * 90 / 21));
    const rise = books.rises.find((x) => x.account === exp.name);
    assert.deepEqual([Number(rise.now_monthly), Number(rise.before_monthly)], [Math.round(6000000 * 30 / 21), 1000000]);
    // the supporter: the books are the owner's; the fixed costs only
    const sup = await supporter();
    await asClaims(db, sup, async () => {
      const c = (await q1('SELECT public.goal_costs($1::date, $2::date, $3::date) AS c', [start, end, SEED_ANCHOR])).c;
      assert.deepEqual([c.source, c.books_owner_only, Number(c.expenses), c.rises.length], ['fixed', true, 21000000, 0]);
    });
  });
});

test('a young store: the run rate over its own days, and a committed goal from the trend alone, 20% under it (the operator\'s setting)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const first = (await q1("SELECT min(purchased_at AT TIME ZONE app.business_tz())::date::text AS d FROM public.v_valid_invoices WHERE status = 'completed'")).d;
    const asOf = addDays(first, 44);   // 45 days of sales
    const prop = async () => {
      const l = (await q1('SELECT public.goal_levers($1::date) AS l', [asOf])).l;
      return { l, p: (await q1('SELECT public.goal_period_proposal($1::date, $2::date, $1::date, $3::jsonb) AS p', [asOf, addDays(asOf, 89), JSON.stringify(l)])).p };
    };
    const { l, p } = await prop();
    assert.deepEqual([p.new_store, p.history_days, p.new_store_pct], [true, 45, 20]);
    assert.equal(Number(p.run_rate), Math.round(Number(l.profit_90) / 45 * 90));
    const want = (down) => Math.min(Math.max(Math.floor(Number(p.baseline) * (1 - down) / 100000) * 100000, 100000), Number(p.proposed));
    assert.equal(Number(p.committed), want(0.2), 'the trend 20% under, no tools');
    assert.match(p.commit_rule, /young store/);
    await asSuper(async () => {
      await db.query('INSERT INTO public.platform_operators (user_id) VALUES ($1) ON CONFLICT DO NOTHING', [ownerOf(A).sub]);
    });
    await db.query('SELECT public.operator_set_goal_settings($1::jsonb)', [JSON.stringify({ new_store_pct: 30 })]);
    assert.equal(Number((await prop()).p.committed), want(0.3));
    await expectSqlError(db, 'SELECT public.operator_set_goal_settings($1::jsonb)', [JSON.stringify({ gap_days: 11 })], '22023');
    // a store with a full 90 days: as before
    const old = (await q1('SELECT public.goal_period_proposal($1::date, $2::date, $1::date, public.goal_levers($1::date)) AS p', [SEED_ANCHOR, addDays(SEED_ANCHOR, 89)])).p;
    assert.deepEqual([old.new_store, old.history_days], [false, 90]);
  });
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.operator_set_goal_settings($1::jsonb)', [JSON.stringify({ new_store_pct: 30 })], '42501'));
});
