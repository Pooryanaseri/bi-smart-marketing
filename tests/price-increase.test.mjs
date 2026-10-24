// Migration 0108: price rises that pay by the measured response to price, a +5% test where nothing was measured,
// never above competitors, below-cost products always listed; every price change audited and measured later.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const rows = async (sql, params) => (await db.query(sql, params)).rows;
const rises = () => rows('SELECT *, evidence FROM public.price_increase_suggestions($1::date)', [SEED_ANCHOR]);

test('a rise is proposed only with a positive expected gain; +5% where discounts showed no effect; rounded to 1,000 toman', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await rises();
    assert.ok(r.length > 0);
    for (const x of r.filter((y) => y.reason === 'raise_pays' || y.reason === 'uncertain')) {
      assert.ok(Number(x.delta_np_per_week) > 0, x.sku);
      // 0113: "pays" only when the gain holds at the most price-sensitive end of the 95% range; else not proven
      assert.equal(x.reason, Number(x.worst_case_np_per_week) > 0 ? 'raise_pays' : 'uncertain', x.sku);
      assert.equal(Number(x.proposed_price) % 1000, 0);
      if (Number(x.evidence.slope_used) === 0) assert.equal(Number(x.step_pct), 5, `${x.sku}: no measured effect, a test step`);
      assert.ok(Number(x.worst_case_np_per_week) <= Number(x.delta_np_per_week));
    }
  });
});

test('never above the competitors\' median; a product sold below today\'s cost is always listed', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const first = (await rises()).find((x) => x.reason === 'raise_pays' || x.reason === 'uncertain');
    // a competitor that sells for the current price: no rise above it
    const t = (await q1("SELECT public.track_competitor_product($1, 'رقیب', 'manual', NULL, NULL) AS r", [first.product_id])).r;
    await db.query("SELECT public.record_competitor_price($1, $2, 'in_stock', now(), 'manual', 'pr-test-1')", [t.tracking_id, Number(first.price)]);
    const again = (await rises()).find((x) => x.product_id === first.product_id);
    assert.ok(!again || !['raise_pays', 'uncertain'].includes(again.reason), 'held at the competitors\' price');
    const other = (await rises()).find((x) => x.product_id !== first.product_id) ?? first;
    await db.query('SELECT public.set_replacement_cost($1, $2)', [other.product_id, Number(other.price) * 1.1]);
    const below = (await rises()).find((x) => x.product_id === other.product_id);
    assert.equal(below.reason, 'below_cost');
    assert.ok(Number(below.proposed_price) >= Number(other.price) * 1.1);
  });
});

test('a price change is audited and measured against the other products once 28 days have passed', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const p = await q1('SELECT id, sale_price FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
    await db.query('UPDATE public.products SET sale_price = sale_price + 10000 WHERE id = $1', [p.id]);
    const a = await asRole(db, 'none', () => q1(`SELECT before ->> 'sale_price' AS b, after ->> 'sale_price' AS a FROM public.audit_log
      WHERE entity = 'product' AND entity_id = $1 ORDER BY seq DESC LIMIT 1`, [p.id]));
    assert.equal(Number(a.a) - Number(a.b), 10000);
    assert.equal((await rows('SELECT * FROM public.price_change_results(current_date)')).filter((r) => r.product_id === p.id).length, 0, 'not 28 days yet');
    const later = await rows("SELECT * FROM public.price_change_results(current_date + 40)");
    const mine = later.find((r) => r.product_id === p.id);
    assert.ok(mine, 'measured after 28 days');
    assert.ok(['too_few_sales', 'more_profit', 'less_profit'].includes(mine.verdict));
    assert.equal(Number(mine.new_price) - Number(mine.old_price), 10000);
  });
});
