// Migration 0110: profit per product after returns, discounts, holding stock and today's purchase cost.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const AS_OF = '2026-10-20';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const pnl = (sku) => q1('SELECT * FROM public.product_pnl($1::date, 30) WHERE sku = $2', [AS_OF, sku]);

const settings = (ret, hold) => asRole(db, 'none', () => db.query(`INSERT INTO public.analytics_settings (seller_id, return_cost_per_order, holding_cost_pct_month)
  VALUES ($1, $2, $3) ON CONFLICT (seller_id) DO UPDATE SET return_cost_per_order = $2, holding_cost_pct_month = $3`, [A, ret, hold]));

/** a fresh product of store A: 10 received, cost 60,000, price 100,000; sales and returns given as [qty, status, discount] */
async function product(sku, sales, { cost = 60000, replacement = null } = {}) {
  return asRole(db, 'none', async () => {
    const p = await q1(`INSERT INTO public.products (seller_id, sku, name, cost_price, sale_price, replacement_cost, replacement_cost_at, is_active)
      VALUES ($1, $2, 'کالای آزمون', $3, 100000, $4, CASE WHEN $4::numeric IS NOT NULL THEN '2026-10-15'::date END, true) RETURNING id`, [A, sku, cost, replacement]);
    await db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at)
      VALUES ($1, $2, 'receipt', 10, '2026-09-01T08:00:00Z')`, [A, p.id]);
    for (const [i, [qty, status, disc]] of sales.entries()) {
      const inv = await q1(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, total_amount, purchased_at)
        VALUES ($1, $2, $3, $4, $4, '2026-10-10T08:00:00Z') RETURNING id`, [A, `PNL-${sku}-${i}`, status, qty * 100000 - disc]);
      await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
        VALUES ($1, $2, $3, $4, 100000, $5, $6, $4::int * (100000 - $6::numeric) - $5::numeric)`, [A, inv.id, p.id, qty, disc, cost]);
    }
    return p.id;
  });
}

test('without any costs entered: recorded profit only, and the evidence says what was counted as zero', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await settings(null, null);
    await product('PNL-1', [[2, 'completed', 0], [1, 'completed', 10000]]);
    const r = await pnl('PNL-1');
    assert.deepEqual([r.units, Number(r.revenue), Number(r.discounts), Number(r.return_costs), Number(r.holding_cost), Number(r.replacement_gap)],
      [3, 290000, 10000, 0, 0, 0]);
    assert.equal(Number(r.profit_after_all), Number(r.net_profit));
    assert.equal(r.verdict, 'ok');
    assert.deepEqual(Object.keys(r.evidence.notes).sort(), ['holding_cost', 'holding_stock', 'return_cost']);
  });
});

test('returns, holding and a higher purchase cost today turn a profitable-looking product into a loss', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await settings(50000, 3);
    await product('PNL-2', [[1, 'completed', 0], [1, 'returned', 0], [1, 'returned', 0]], { replacement: 95000 });
    const r = await pnl('PNL-2');
    assert.equal(r.returned_units, 2);
    assert.equal(Number(r.return_costs), 100000, 'two returned orders × 50,000');
    // 10 received − 0 sold through inventory events here: today's stock 10 × 95,000 × 3% × 30/30.4375 months
    assert.equal(Number(r.holding_cost), Math.round(10 * 95000 * 0.03 * 30 / 30.4375));
    assert.equal(Number(r.replacement_gap), 35000, 'one unit sold at 60,000 now costs 95,000');
    assert.equal(r.verdict, 'loss');
    assert.ok(Number(r.profit_after_all) < 0);
    const rows = (await db.query('SELECT sku FROM public.product_pnl($1::date, 30)', [AS_OF])).rows.map((x) => x.sku);
    assert.ok(rows.indexOf('PNL-2') < rows.indexOf('PNL-1') || rows.indexOf('PNL-1') === -1, 'worst first');
  });
});

test('cancelled and fraudulent invoices never count (GR-08); another store sees none of it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await product('PNL-3', [[1, 'completed', 0], [5, 'cancelled', 0], [5, 'fraudulent', 0]]);
    const r = await pnl('PNL-3');
    assert.deepEqual([r.units, Number(r.revenue)], [1, 100000]);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal(await pnl('PNL-3'), undefined);
  });
  assert.equal((await q1("SELECT has_function_privilege('anon', 'public.product_pnl(date,integer)', 'EXECUTE') AS x")).x, false);
});
