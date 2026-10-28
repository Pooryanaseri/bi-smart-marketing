// Migration 0147: «نشتی سود» — stale prices after a cost rise, loss-making lines, outsized hand-given discounts, old credit.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const AS_OF = '2030-02-28';
const STAFF = tenant(A).sub;
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const admin = (fn) => asRole(db, 'none', fn, 'authenticated');
const leaks = async () => (await db.query('SELECT public.profit_leaks($1) AS r', [AS_OF])).rows[0].r;
const of = (r, k) => r.leaks.find((l) => l.key === k);

async function sale(n, { product, qty = 1, price = 100000, cost = 60000, discount = 0, lineDiscount = 0, by = null, status = 'completed' }) {
  return admin(async () => {
    const lineProfit = qty * price - lineDiscount - qty * cost;
    const inv = (await db.query(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, discount_amount, total_amount, net_profit, purchased_at, recorded_by)
      VALUES ($1, $2, $3, $4::numeric, $5::numeric, $4::numeric - $5::numeric, $6::numeric, '2030-02-20 12:00', $7) RETURNING id`, [A, `LK-${n}`, status, qty * price, discount, lineProfit - discount, by])).rows[0].id;
    await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
      VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`, [A, inv, product, qty, price, lineDiscount, cost, lineProfit]);
  });
}

test('each leak with its amount, examples and where to fix it; nothing counted from cancelled invoices', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [p1, p2] = (await db.query('SELECT id FROM public.products WHERE is_active ORDER BY sku LIMIT 2')).rows.map((r) => r.id);
    await admin(() => db.query('UPDATE public.products SET sale_price = 100000, cost_price = 60000 WHERE id = ANY($1)', [[p1, p2]]));
    // the purchase price of p1 rose to 80,000; 5 sold in the window: 5 x 20,000 not charged
    await db.query('SELECT public.set_replacement_cost($1, 80000)', [p1]);
    await sale(1, { product: p1, qty: 5 });
    await sale(2, { product: p1, qty: 50, status: 'cancelled' });
    // p2 sold at a loss once (a 50,000 hand discount on a 40,000 margin)
    await sale(3, { product: p2, lineDiscount: 50000 });
    const r = await leaks();
    const stale = of(r, 'stale_prices');
    assert.equal(stale.count, 1);
    assert.equal(Number(stale.amount), 100000, '(80,000 - 60,000) x 5, cancelled never counts');
    assert.equal(stale.examples[0].units, 5);
    assert.equal(stale.link, '/pricing#lag-h');
    const loss = of(r, 'loss_lines');
    assert.equal(Number(loss.amount), 10000);
    assert.ok(Number(r.total) >= 110000);
    for (const l of r.leaks) assert.ok(l.rule && l.link, l.key);
  });
});

test('a member whose hand-given discounts are far above the store\'s: the excess', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const p = (await db.query('SELECT id FROM public.products WHERE is_active ORDER BY sku OFFSET 2 LIMIT 1')).rows[0].id;
    for (let k = 0; k < 6; k++) await sale(10 + k, { product: p, by: ownerOf(A).sub });            // the owner: no discount
    for (let k = 0; k < 4; k++) await sale(20 + k, { product: p, by: STAFF, discount: 20000 });    // staff: 20% off each
    const d = of(await leaks(), 'manual_discounts');
    assert.equal(d.count, 1);
    assert.equal(d.examples[0].member, 'کارمند');
    assert.ok(Number(d.amount) > 0 && Number(d.amount) < 80000, `the part above the store's share, not all of it (${d.amount})`);
  });
});

test('owner only', async () => {
  await asClaims(db, tenant(A), () => expectSqlError(db, 'SELECT public.profit_leaks($1)', [AS_OF], '42501'));
});
