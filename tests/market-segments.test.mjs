// Migration 0142: local / tourist / wholesaler customers of a southern bazaar store, by explainable rules.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const AS_OF = '2026-10-01';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const admin = (fn) => asRole(db, 'none', fn, 'authenticated');

/** a customer with invoices of the given units on the given days (valid, completed) */
async function shopper(code, phone, orders) {
  const c = (await db.query('INSERT INTO public.customers (seller_id, code, phone) VALUES ($1, $2, $3) RETURNING id', [A, code, phone])).rows[0].id;
  const p = (await db.query('SELECT id FROM public.products WHERE seller_id = $1 ORDER BY sku LIMIT 1', [A])).rows[0].id;
  for (const [i, [day, units]] of orders.entries()) {
    const inv = (await db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, $3, 'completed', $4, $4, $5, $6::date + time '12:00') RETURNING id`, [A, c, `${code}-${i}`, units * 100000, units * 30000, day])).rows[0].id;
    await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
      VALUES ($1, $2, $3, $4, 100000, 70000, $5)`, [A, inv, p, units, units * 30000]);
  }
  return c;
}

test('wholesaler, tourist, local and unclassified, each with its evidence', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const ids = await admin(async () => {
      await db.query('INSERT INTO public.analytics_settings (seller_id, local_mobile_prefixes, wholesale_min_units) VALUES ($1, $2, 20) ON CONFLICT (seller_id) DO UPDATE SET local_mobile_prefixes = EXCLUDED.local_mobile_prefixes, wholesale_min_units = 20', [A, '{0917,0916}']);
      return {
        wholesale: await shopper('T-WH', '09171111111', [['2026-08-02', 40], ['2026-08-20', 30], ['2026-09-10', 25]]),
        tourist: await shopper('T-TR', '09121234567', [['2026-09-20', 2], ['2026-09-22', 1]]),
        tourist1: await shopper('T-TR1', '+989141234567', [['2026-09-25', 3]]),
        irancell: await shopper('T-IR', '09351234567', [['2026-09-20', 2], ['2026-09-21', 1]]),
        local: await shopper('T-LO', '09179999999', [['2026-06-05', 1], ['2026-07-12', 2], ['2026-09-01', 1]]),
        localVisit: await shopper('T-LV', '09161234567', [['2026-09-28', 2]]),
      };
    });
    const rows = (await db.query('SELECT * FROM public.market_segments($1)', [AS_OF])).rows;
    const of = (id) => rows.find((r) => r.customer_id === id);
    assert.equal(of(ids.wholesale).market_segment, 'wholesaler');
    assert.equal(Number(of(ids.wholesale).evidence.median_units_per_order), 30);
    assert.equal(of(ids.wholesale).evidence.wholesale_threshold_source, 'owner');
    assert.equal(of(ids.tourist).market_segment, 'tourist');
    assert.equal(of(ids.tourist).confidence, 'high', 'two purchases in the span');
    assert.equal(of(ids.tourist).evidence.prefix_local, false);
    assert.equal(of(ids.tourist1).market_segment, 'tourist', '+98 numbers are read too');
    assert.equal(of(ids.tourist1).confidence, 'medium');
    assert.equal(of(ids.irancell).market_segment, 'unclassified', 'a number without a region never makes a tourist');
    assert.equal(of(ids.irancell).evidence.reason, 'short_visit_number_without_region');
    assert.equal(of(ids.local).market_segment, 'local');
    assert.equal(of(ids.localVisit).market_segment, 'unclassified');
    assert.equal(of(ids.localVisit).evidence.reason, 'short_visit_local_number');
    // cancelled invoices do not count (GR-08)
    await admin(() => db.query("UPDATE public.invoices SET status = 'cancelled' WHERE seller_id = $1 AND order_number LIKE 'T-WH-%'", [A]));
    assert.equal((await db.query('SELECT 1 FROM public.market_segments($1) WHERE customer_id = $2', [AS_OF, ids.wholesale])).rowCount, 0);
  });
});

test('without the owner\'s list, local prefixes come from established customers', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await admin(async () => {
      await db.query('INSERT INTO public.analytics_settings (seller_id) VALUES ($1) ON CONFLICT (seller_id) DO UPDATE SET local_mobile_prefixes = NULL', [A]);
      for (const k of [1, 2, 3]) await shopper(`T-EST${k}`, `0917000000${k}`, [['2026-05-05', 1], ['2026-08-05', 1]]);
    });
    const r = (await db.query('SELECT evidence FROM public.market_segments($1) LIMIT 1', [AS_OF])).rows[0];
    assert.ok(r.evidence.local_prefixes.includes('0917'));
    assert.match(r.evidence.local_prefixes_source, /derived/);
  });
});

test('the nightly refresh stores the result; per store; only the worker writes', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.refresh_market_segments($1)', [AS_OF], '42501');
    await expectSqlError(db, "INSERT INTO public.customer_market_segments (seller_id, customer_id, market_segment, confidence, evidence, as_of) SELECT seller_id, id, 'local', 'low', '{}', now() FROM public.customers LIMIT 1", [], '42501');
    const r = await asRole(db, 'app_worker', async () => (await db.query('SELECT public.refresh_market_segments($1) AS r', [AS_OF])).rows[0].r);
    const live = (await db.query('SELECT count(*)::int AS n FROM public.market_segments($1)', [AS_OF])).rows[0].n;
    assert.equal(r.customers, live);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.customer_market_segments')).rows[0].n, live);
    const again = await asRole(db, 'app_worker', async () => (await db.query('SELECT public.refresh_market_segments($1) AS r', [AS_OF])).rows[0].r);
    assert.equal(again.customers, live, 'idempotent: rows updated, not duplicated');
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.customer_market_segments')).rows[0].n, live);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(B))]);
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.customer_market_segments WHERE seller_id = $1', [A])).rows[0].n, 0, 'B sees none of A\'s');
  });
});

test('settings are checked', async () => {
  await asClaims(db, ownerOf(A), () => admin(async () => {
    await db.query('INSERT INTO public.analytics_settings (seller_id) VALUES ($1) ON CONFLICT (seller_id) DO NOTHING', [A]);
    await expectSqlError(db, "UPDATE public.analytics_settings SET local_mobile_prefixes = '{917}' WHERE seller_id = $1", [A], '23514');
    await expectSqlError(db, 'UPDATE public.analytics_settings SET tourist_max_span_days = 0 WHERE seller_id = $1', [A], '23514');
  }));
});
