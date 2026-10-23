// Migration 0098: what a product costs to buy today, from purchases and the owner; every profit gate uses the greater of
// that and the average cost; lagging prices listed with their evidence. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const product = () => q1(`SELECT id, cost_price::float8 AS cost, sale_price::float8 AS price FROM public.products
  WHERE is_active AND sale_price > cost_price ORDER BY sku LIMIT 1`);
const costs = (id) => q1('SELECT cost_price::float8 c, replacement_cost::float8 r, decision_cost::float8 d, replacement_cost_at::text at FROM public.products WHERE id = $1', [id]);

test('a recorded purchase sets the replacement cost to its landed unit cost; the latest purchase wins', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const pr = await product();
    const sup = (await q1("SELECT public.acc_create_supplier('پخش نمونه', '09120000000') AS id")).id;
    const buy = (unit, date) => db.query('SELECT public.acc_purchase($1)', [{ idempotency_key: `t-${randomUUID()}`, supplier_id: sup,
      date, items: [{ product_id: pr.id, quantity: 2, unit_cost: unit }] }]);
    await buy(pr.cost * 1.5, SEED_ANCHOR);
    let c = await costs(pr.id);
    assert.equal(c.r, Math.round(pr.cost * 1.5 * 100) / 100);
    assert.equal(c.at, SEED_ANCHOR);
    assert.equal(c.d, Math.max(c.c, c.r), 'decision cost = the greater');
    // an older purchase entered later does not overwrite a newer price
    await buy(pr.cost * 0.5, '2026-09-01');
    assert.equal((await costs(pr.id)).r, c.r);
  });
});

test('the owner sets it (audited); staff cannot; a lower replacement cost never lowers the decision cost', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    await db.query('SELECT public.set_replacement_cost($1, $2)', [pr.id, pr.cost * 0.5]);
    assert.equal((await costs(pr.id)).d, pr.cost, 'cheaper today: the books\' cost still counts');
    await db.query('SELECT public.set_replacement_cost($1, $2)', [pr.id, pr.cost * 2]);
    assert.equal((await costs(pr.id)).d, pr.cost * 2);
    const a = await asRole(db, 'none', async () => (await q1(`SELECT after ->> 'replacement_cost' v FROM public.audit_log
      WHERE seller_id = $1 AND entity = 'product' ORDER BY seq DESC LIMIT 1`, [A])).v);
    assert.equal(Number(a), pr.cost * 2);
    await expectSqlError(db, 'SELECT public.set_replacement_cost($1, -1)', [pr.id], '23514');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    await expectSqlError(db, 'SELECT public.set_replacement_cost($1, 1)', [pr.id], '42501');
    await expectSqlError(db, 'UPDATE public.products SET decision_cost = 1 WHERE id = $1', [pr.id], '428C9');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    await expectSqlError(db, 'SELECT public.set_replacement_cost($1, 1)', [pr.id], 'P0002');
  });
});

test('the gates price at the decision cost: discount response, markdown and competitor margin follow it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    const before = await q1('SELECT cost::float8 c FROM public.product_discount_response($1::date) WHERE product_id = $2', [SEED_ANCHOR, pr.id]);
    await db.query('SELECT public.set_replacement_cost($1, $2)', [pr.id, pr.price * 1.1]);
    const after = await q1('SELECT cost::float8 c FROM public.product_discount_response($1::date) WHERE product_id = $2', [SEED_ANCHOR, pr.id]);
    if (before) assert.equal(after.c, Math.round(pr.price * 1.1 * 100) / 100, 'discount response at today\'s cost');
    // no gate function reads the average cost directly any more
    for (const fn of ['app.submit_campaign_at(uuid,date)', 'public.generate_suggestions(date)', 'public.markdown_plan(date)',
      'public.competitor_alerts(date)', 'public.product_discount_response(date,integer)', 'public.basket_rule_significance(date)']) {
      const src = (await q1('SELECT pg_get_functiondef($1::regprocedure) AS s', [fn])).s;
      assert.doesNotMatch(src, /\b(pr|p|pb)\.cost_price\b/, fn);
    }
  });
});

test('lagging prices: below today\'s cost first, the margin now and at replacement, the price that keeps the margin', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const pr = await product();
    await db.query('SELECT public.set_replacement_cost($1, $2)', [pr.id, pr.price * 1.05]);
    const r = await q1('SELECT * FROM public.lagging_prices() LIMIT 1');
    assert.equal(r.product_id, pr.id);
    assert.equal(r.below_cost, true);
    const m = (pr.price - pr.cost) / pr.price;
    assert.ok(Math.abs(Number(r.margin_now) - m) < 1e-3);
    assert.ok(Number(r.margin_at_replacement) < 0);
    assert.ok(Math.abs(Number(r.price_to_keep_margin) - pr.price * 1.05 / (1 - m)) <= 50);
    await db.query('SELECT public.set_replacement_cost($1, NULL)', [pr.id]);
    assert.equal((await db.query('SELECT 1 FROM public.lagging_prices() WHERE product_id = $1', [pr.id])).rowCount, 0);
  });
});
