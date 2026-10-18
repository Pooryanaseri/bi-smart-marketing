// Migration 0049: category response to discount depth (observational; used only to withhold a discount).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

/** a category with one product sold every week for 30 weeks; units(week, discountPct) decides the volume */
async function category(name, units) {
  const cat = (await q1('INSERT INTO public.product_categories (name) VALUES ($1) RETURNING id', [name])).id;
  const prod = (await q1(`INSERT INTO public.products (category_id, sku, name, cost_price, sale_price) VALUES ($1, $2, $3, 50000, 100000) RETURNING id`,
    [cat, `CD-${randomUUID().slice(0, 6)}`, name])).id;
  const cust = (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`CD-${randomUUID().slice(0, 6)}`])).id;
  for (let w = 1; w <= 30; w++) {
    const pct = w % 3 === 0 ? 0 : (w % 3) * 10;           // 0, 10 or 20 %
    const q = units(w, pct), price = 100000, disc = (q * price * pct) / 100;
    const at = new Date(Date.parse(`${SEED_ANCHOR}T08:00:00Z`) - w * 7 * 86400000).toISOString();
    const inv = (await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, discount_amount, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'completed', $3::numeric, $4::numeric, $3::numeric - $4::numeric, 1000, $5) RETURNING id`, [cust, `CD-${randomUUID().slice(0, 8)}`, q * price, disc, at])).id;
    await db.query(`INSERT INTO public.invoice_items (invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
      VALUES ($1, $2, $3, $4, $5, 50000, $6)`, [inv, prod, q, price, disc, q * (price - 50000) - disc]);
  }
  return cat;
}

test('unresponsive, responsive and unknown categories with the slope and its interval; isolated', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const flat = await category('آزمون بی‌اثر', (w) => 10 + (w % 2));                 // same sales whatever the discount
    const resp = await category('آزمون حساس', (w, pct) => 5 + pct + (w % 2));          // +1 unit per discount point
    const rows = (await db.query('SELECT * FROM public.category_discount_response($1::date)', [SEED_ANCHOR])).rows;
    const f = rows.find((r) => r.category_id === flat), r = rows.find((x) => x.category_id === resp);
    assert.equal(f.verdict, 'unresponsive', JSON.stringify(f));
    assert.ok(Number(f.slope_hi) <= 0.005);
    assert.equal(r.verdict, 'responsive', JSON.stringify(r));
    assert.ok(Number(r.slope_lo) > 0 && Number(r.units_change_per_10pp) > 0);
    assert.ok(f.weeks >= 12 && f.discounted_weeks >= 4);
    assert.match(f.evidence.observational, /never to raise/);
  });
  await asClaims(db, tenant(B), async () => {
    assert.ok(!(await db.query('SELECT category_name FROM public.category_discount_response($1::date)', [SEED_ANCHOR])).rows
      .some((r) => r.category_name.startsWith('آزمون')), 'B sees only its own categories');
  });
});
