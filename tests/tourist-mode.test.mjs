// Migration 0148: «فصل گردشگری» — what tourists buy and buy together; names for price tags.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const admin = (fn) => asRole(db, 'none', fn, 'authenticated');

test('the Jalali month from fixed Gregorian starts', async () => {
  const m = async (d) => (await db.query('SELECT app.jalali_month($1::date) AS m', [d])).rows[0].m;
  assert.equal(await m('2026-03-21'), 1);
  assert.equal(await m('2026-09-23'), 7);
  assert.equal(await m('2026-12-31'), 10);
  assert.equal(await m('2027-01-20'), 10);
  assert.equal(await m('2027-02-25'), 12);
});

test('with 5+ customers classified tourist, their own purchases; pairs bought together twice', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const [p1, p2, p3] = (await db.query('SELECT id FROM public.products WHERE is_active AND sale_price > cost_price ORDER BY sku LIMIT 3')).rows.map((r) => r.id);
    await admin(async () => {
      for (let k = 0; k < 5; k++) {
        const c = (await db.query("INSERT INTO public.customers (seller_id, code, phone) VALUES ($1, $2, $3) RETURNING id", [A, `TR-${k}`, `0915000000${k}`])).rows[0].id;
        await db.query("INSERT INTO public.customer_market_segments (seller_id, customer_id, market_segment, confidence, evidence, as_of) VALUES ($1, $2, 'tourist', 'high', '{}', '2030-03-01')", [A, c]);
        const inv = (await db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
          VALUES ($1, $2, $3, 'completed', 1, 1, 1, '2030-03-25 12:00') RETURNING id`, [A, c, `TRI-${k}`])).rows[0].id;
        const items = k < 3 ? [p3, p2] : [p3];
        for (const p of items) await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
          VALUES ($1, $2, $3, 2, 1, 1, 0)`, [A, inv, p]);
      }
    });
    const fav = (await db.query("SELECT * FROM public.tourist_favorites('2030-03-31', 60)")).rows;
    assert.equal(fav[0].basis, 'tourist_customers');
    assert.equal(fav[0].product_id, p3);
    assert.equal(Number(fav[0].units), 10);
    assert.equal(fav[0].buyers, 5);
    assert.ok(!fav.some((f) => f.product_id === p1), 'only what tourists bought');
    const pairs = (await db.query("SELECT * FROM public.tourist_pairs('2030-03-31', 60)")).rows;
    assert.equal(pairs.length, 1);
    assert.deepEqual([pairs[0].together, [pairs[0].a_id, pairs[0].b_id].sort().join()], [3, [p2, p3].sort().join()]);
  });
});

test('without enough tourists: the season\'s months against the rest; names for tags, per store', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const fav = (await db.query("SELECT * FROM public.tourist_favorites('2026-10-01')")).rows;
    if (fav.length) assert.equal(fav[0].basis, 'tourist_months');
    for (const f of fav) if (f.lift != null) assert.ok(Number(f.lift) >= 1, 'sold more in the season than the rest of the year');
    const p = (await db.query('SELECT id FROM public.products ORDER BY sku LIMIT 1')).rows[0].id;
    await db.query("UPDATE public.products SET name_en = 'Cotton shawl', name_ar = 'شال قطني' WHERE id = $1", [p]);
    assert.equal((await db.query('SELECT name_ar FROM public.products WHERE id = $1', [p])).rows[0].name_ar, 'شال قطني');
  });
  await asClaims(db, tenant(B), async () => {
    const p = await admin(async () => (await db.query('SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1', [A])).rows[0].id);
    assert.equal((await db.query("UPDATE public.products SET name_en = 'x' WHERE id = $1", [p])).rowCount, 0, 'another store cannot rename A\'s product');
  });
});
