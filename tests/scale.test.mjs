// Migration 0072: what only a large store showed. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0b5', role: 'authenticated', seller_id: A };
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

test('Fisher test with the counts of a large store: a probability, not an underflow error; small counts unchanged', async () => {
  const big = Number((await q1('SELECT app.fisher_greater(3000, 25000, 25000, 300000) AS p')).p);
  assert.ok(Number.isFinite(big) && big >= 0 && big <= 1, String(big));
  assert.ok(big < 1e-50, 'far more co-purchases than chance: a tiny p-value');
  const none = Number((await q1('SELECT app.fisher_greater(2083, 25000, 25000, 300000) AS p')).p);
  assert.ok(none > 0.4 && none <= 1, `about the expected count: no evidence (${none})`);
  // a hand-checked small case: 2x2 table [[3,1],[1,3]] (one-sided p = 17/70)
  assert.ok(Math.abs(Number((await q1('SELECT app.fisher_greater(3, 4, 4, 8) AS p')).p) - 17 / 70) < 1e-9);
});

test('ml_score: at most 3 contributions per customer, largest first', async () => {
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', () => db.query("SELECT public.ml_score('churn_logreg', '2026-09-27')"));
    const rows = await asRole(db, 'none', async () => (await db.query(`SELECT explanation -> 'top_contributions' AS t FROM public.ml_predictions
      WHERE seller_id = $1 AND model_key = 'churn_logreg' AND as_of = '2026-09-27' AND source = 'model'`, [A])).rows);
    assert.ok(rows.length > 0, 'the seeded store has a champion churn model');
    for (const { t } of rows) {
      assert.ok(t.length >= 1 && t.length <= 3, JSON.stringify(t));
      for (let i = 1; i < t.length; i++) assert.ok(Math.abs(t[i - 1].contribution) >= Math.abs(t[i].contribution), JSON.stringify(t));
    }
  });
});

test('0073 membership memo: per transaction and identity; a revoked membership counts at once, even in the same transaction', async () => {
  const { ownerOf, tenant } = await import('./helpers.mjs');
  const B = seedUuid('seller:arian');
  const staff = tenant(A);
  await asClaims(db, staff, async () => {
    const seen = async () => Number((await q1('SELECT count(*) AS n FROM public.customers')).n);
    const n = await seen();
    assert.ok(n > 0, 'a staff member sees their store');
    assert.equal(await seen(), n, 'the memo answers the same');
    // another identity in the same transaction: its own lookup (the other store's owner sees the other store only)
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal(Number((await q1('SELECT count(*) AS n FROM public.customers WHERE seller_id = $1', [A])).n), 0);
    assert.ok(Number((await q1('SELECT count(*) AS n FROM public.customers')).n) > 0);
    // back to the staff member, whose membership is revoked now: nothing, at once
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(staff)]);
    assert.equal(await seen(), n);
    await asRole(db, 'none', () => db.query("UPDATE public.seller_members SET status = 'revoked' WHERE seller_id = $1 AND user_id = $2", [A, staff.sub]));
    assert.equal(await seen(), 0, 'revoked: the memo is cleared by the change');
  });
});

test('0073 import: the possible-duplicate warning still names the other customer with the same mobile', async () => {
  const { ownerOf } = await import('./helpers.mjs');
  await asClaims(db, ownerOf(A), async () => {
    const r = (await q1("SELECT public.import_batch('customers', $1, $2::jsonb) AS r", [`dup-${Date.now()}-x`,
      JSON.stringify([{ code: 'DUP-1', phone: '۰۹۱۲۷۷۷۸۸۸۹' }, { code: 'DUP-2', phone: '+989127778889' }])])).r;
    const w = (await db.query("SELECT record_key, value_preview FROM public.import_errors WHERE batch_id = $1 AND code = 'possible_duplicate_customer' ORDER BY row_number",
      [r.batch_id])).rows;
    assert.deepEqual(w, [{ record_key: 'DUP-1', value_preview: 'DUP-2' }, { record_key: 'DUP-2', value_preview: 'DUP-1' }]);
  });
});

test('0073 seller memo: the same claims under another database role get their own answer', async () => {
  // a job identity (no membership): trusted as app_worker, nobody as a plain authenticated session
  await asClaims(db, JOB, async () => {
    assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null, 'authenticated without membership: no seller');
    assert.equal((await asRole(db, 'app_worker', () => q1('SELECT app.current_seller_id() AS s'))).s, A, 'the worker role is trusted');
    assert.equal((await q1('SELECT app.current_seller_id() AS s')).s, null, 'back to authenticated: no seller again');
  });
});

test('0074 customer_rfm_fast: a current snapshot is exactly the live result; any invoice or setting change since falls back to live', async () => {
  const { ownerOf } = await import('./helpers.mjs');
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', () => db.query("SELECT public.refresh_analytics_snapshots('2026-10-01', true)"));
    // as if computed by the nightly run an hour from now (a fresh database was just seeded: its invoices are minutes old)
    await asRole(db, 'none', () => db.query("UPDATE public.customer_metrics_daily SET computed_at = now() + interval '1 hour' WHERE seller_id = $1 AND as_of = '2026-10-01'", [A]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const current = async () => (await q1("SELECT app.rfm_snapshot_current($1, '2026-10-01') AS c", [A])).c;
    const same = async () => (await q1(`SELECT (SELECT count(*) FROM (SELECT * FROM public.customer_rfm('2026-10-01') EXCEPT ALL SELECT * FROM public.customer_rfm_fast('2026-10-01')) a)
      + (SELECT count(*) FROM (SELECT * FROM public.customer_rfm_fast('2026-10-01') EXCEPT ALL SELECT * FROM public.customer_rfm('2026-10-01')) b) AS d`)).d;
    assert.equal(await current(), true, 'just computed');
    assert.equal(Number(await same()), 0, 'snapshot rows = live rows');
    const one = await q1(`SELECT c.id FROM public.customers c JOIN public.invoices i ON i.customer_id = c.id GROUP BY c.id ORDER BY count(*) DESC LIMIT 1`);
    assert.deepEqual(await q1("SELECT * FROM public.customer_rfm_one('2026-10-01', $1)", [one.id]),
      await q1("SELECT * FROM public.customer_rfm('2026-10-01') WHERE customer_id = $1", [one.id]));
    assert.equal(await q1("SELECT * FROM public.customer_rfm_one('2026-10-01', $1)", ['00000000-0000-4000-8000-000000000000']), undefined, 'no purchases: no row');
    // a new order of today (created after the snapshot, dated as of today or later) does not matter for "as of 2026-10-01"
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');   // set the times directly (no touch trigger)
      await db.query(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, total_amount, net_profit, purchased_at, created_at, updated_at)
        VALUES ($1, 'RFM-NEW', 'completed', 1000, 1000, 100, '2026-10-02 10:00+03:30', now() + interval '2 hours', now() + interval '2 hours')`, [A]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    assert.equal(await current(), true, 'a new order dated after as_of');
    // a changed older invoice (a late return, a corrected date) makes it not current: live results again
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');
      await db.query("UPDATE public.invoices SET updated_at = now() + interval '2 hours' WHERE id = (SELECT id FROM public.invoices WHERE seller_id = $1 AND purchased_at < '2026-09-01' LIMIT 1)", [A]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    assert.equal(await current(), false, 'an older invoice changed');
    assert.equal(Number(await same()), 0);
  });
});

test('0076 basket snapshot: the same rows as live while current; a changed invoice line, setting or (for categories) product falls back to live', async () => {
  const { ownerOf } = await import('./helpers.mjs');
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', () => db.query("SELECT public.refresh_analytics_snapshots('2026-10-01', true)"));
    // as if computed by the nightly run an hour from now (a fresh database was just seeded: its invoices are minutes old)
    await asRole(db, 'none', () => db.query("UPDATE public.basket_snapshots SET computed_at = now() + interval '1 hour' WHERE seller_id = $1 AND as_of = '2026-10-01'", [A]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const snap = await q1("SELECT computed_at, jsonb_array_length(product_stats) AS p, jsonb_array_length(category_stats) AS c FROM public.basket_snapshots WHERE as_of = '2026-10-01'");
    const current = async (products) => (await q1("SELECT app.sales_snapshot_current($1, '2026-10-01', $2, $3) AS c", [A, snap.computed_at, products])).c;
    const diff = async (a, b) => Number((await q1(`SELECT (SELECT count(*) FROM (SELECT * FROM ${a} EXCEPT ALL SELECT * FROM ${b}) x)
      + (SELECT count(*) FROM (SELECT * FROM ${b} EXCEPT ALL SELECT * FROM ${a}) y) AS d`)).d);
    const same = async () => (await diff("app.basket_stats('2026-10-01', 'product')", "app.basket_stats_fast('2026-10-01', 'product')"))
      + (await diff("app.basket_stats('2026-10-01', 'category')", "app.basket_stats_fast('2026-10-01', 'category')"))
      + (await diff("app.basket_unit_profit_live('2026-10-01')", "app.basket_unit_profit('2026-10-01')"));
    assert.equal(await current(true), true, 'just computed');
    assert.ok(snap.p > 0 && snap.c > 0, 'the seeded store has product and category pairs');
    assert.equal(await same(), 0, 'snapshot rows = live rows');
    assert.equal(Number((await q1("SELECT count(*) AS n FROM app.basket_stats_fast('2026-10-01', 'product')")).n), snap.p);

    // a product changed (its category): the category level falls back to live, the product level stays current
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');   // set the times directly (no touch trigger)
      await db.query("UPDATE public.products SET updated_at = now() + interval '2 hours' WHERE id = (SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1)", [A]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    assert.deepEqual([await current(true), await current(false)], [false, true]);
    assert.equal(await same(), 0);

    // a line added to, changed on or removed from an older invoice changes that invoice (updated_at): before 0076 it did not
    // updated_at as text: a JS Date would drop the microseconds
    const inv = await q1(`SELECT i.id, i.updated_at::text AS updated_at FROM public.invoices i WHERE i.seller_id = $1 AND i.posted_entry_id IS NULL
      AND i.purchased_at < '2026-09-01' AND i.updated_at < now() AND EXISTS (SELECT 1 FROM public.invoice_items it WHERE it.invoice_id = i.id)
      ORDER BY i.purchased_at LIMIT 1`, [A]);
    assert.ok(inv, 'an older unposted invoice with lines');
    const touched = async () => (await q1('SELECT updated_at > $2::timestamptz AS t FROM public.invoices WHERE id = $1', [inv.id, inv.updated_at])).t;
    const item = await q1('SELECT id, quantity FROM public.invoice_items WHERE invoice_id = $1 LIMIT 1', [inv.id]);
    await db.query('SAVEPOINT s');
    await db.query('UPDATE public.invoice_items SET quantity = quantity + 1 WHERE id = $1', [item.id]);
    assert.equal(await touched(), true, 'a changed line');
    await db.query('ROLLBACK TO SAVEPOINT s');
    assert.equal(await touched(), false);
    await db.query('DELETE FROM public.invoice_items WHERE id = $1', [item.id]);
    assert.equal(await touched(), true, 'a removed line');
    await db.query('ROLLBACK TO SAVEPOINT s');
    // which in the freshness check means: not current any more (the time set directly, as by a later transaction)
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');
      await db.query("UPDATE public.invoices SET updated_at = now() + interval '2 hours' WHERE id = $1", [inv.id]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    assert.equal(await current(false), false, 'an older invoice changed');
    assert.equal(await same(), 0);
  });
});

test('0077 market_basket_active_rules: the stored rules while current, the same rows and order as live; a stock change of a consequent falls back to live', async () => {
  const { ownerOf } = await import('./helpers.mjs');
  await asClaims(db, JOB, async () => {
    // computed now, from the data as it is (a stored run from an earlier day of a long-lived database may predate later data)
    await asRole(db, 'none', async () => {
      await db.query("DELETE FROM public.product_affinity_rules WHERE seller_id = $1 AND as_of = '2026-10-01'", [A]);
      await db.query("DELETE FROM public.job_runs WHERE seller_id = $1 AND idempotency_key = 'market_basket:2026-10-01'", [A]);
    });
    await asRole(db, 'app_worker', () => db.query("SELECT public.refresh_product_affinity_rules('2026-10-01')"));
    // as if the nightly job ran an hour from now (a fresh database was just seeded: its invoices are minutes old)
    await asRole(db, 'none', () => db.query("UPDATE public.job_runs SET started_at = now() + interval '1 hour' WHERE seller_id = $1 AND idempotency_key = 'market_basket:2026-10-01'", [A]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const diff = async () => Number((await q1(`SELECT count(*) AS d
      FROM (SELECT row_number() OVER () AS rn, * FROM public.market_basket_active_rules('2026-10-01')) a
      FULL JOIN (SELECT row_number() OVER () AS rn, * FROM public.market_basket_rules('2026-10-01') WHERE is_active) b ON a.rn = b.rn
      WHERE a IS DISTINCT FROM b`)).d);
    const stored = Number((await q1("SELECT count(*) AS n FROM public.product_affinity_rules WHERE as_of = '2026-10-01'")).n);
    assert.ok(stored > 0, 'the seeded store has active rules');
    assert.equal(await diff(), 0, 'stored = live, row for row');
    // a rule's consequent sold out by a back-dated stock move (stock moves carry no change time): live again, still equal
    const r = await q1("SELECT consequent_product_id AS p FROM public.product_affinity_rules WHERE as_of = '2026-10-01' AND (evidence ->> 'consequent_in_stock')::boolean LIMIT 1");
    assert.ok(r, 'a rule whose consequent is in stock');
    const onHand = Number((await q1("SELECT coalesce(sum(quantity), 0) AS q FROM public.inventory_events WHERE product_id = $1 AND occurred_at < app.day_start('2026-10-01')", [r.p])).q);
    await asRole(db, 'none', () => db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at)
      VALUES ($1, $2, 'adjustment', $3, '2026-09-15T10:00:00Z')`, [A, r.p, -onHand]));
    const live = await q1("SELECT consequent_in_stock FROM public.market_basket_rules('2026-10-01') WHERE is_active AND consequent_product_id = $1 LIMIT 1", [r.p]);
    if (live) assert.equal(live.consequent_in_stock, false);
    assert.equal(await diff(), 0, 'falls back to live');
  });
});

test('0077 sales_weekly_store: the same weeks and values as the store series of sales_weekly', async () => {
  const { ownerOf } = await import('./helpers.mjs');
  await asClaims(db, ownerOf(A), async () => {
    for (const metric of ['revenue', 'net_profit', 'units']) {
      for (const weeks of [1, 26, 104]) {
        const a = (await db.query("SELECT week_start::text AS w, value::text AS v FROM public.sales_weekly_store('2026-10-01', $1, $2)", [weeks, metric])).rows;
        const b = (await db.query(`SELECT week_start::text AS w, value::text AS v FROM public.sales_weekly('2026-10-01', $1)
          WHERE scope = 'seller' AND metric = $2 ORDER BY week_start`, [weeks, metric])).rows;
        assert.ok(a.length > 0, `${metric} ${weeks}`);
        assert.deepEqual(a, b, `${metric} ${weeks}`);
      }
    }
  });
});
