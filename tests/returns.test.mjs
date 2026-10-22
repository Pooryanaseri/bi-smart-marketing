// Migration 0085: returns analysis (where returns come from, what they cost, why). Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const PRODUCT = seedUuid('test:returns:product');
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const admin = (fn) => asRole(db, 'none', fn);
const rates = async (days = 365) => (await db.query('SELECT * FROM public.return_rates($1::date, $2)', [SEED_ANCHOR, days])).rows;
const row = (rows, dim, key) => rows.find((r) => r.dimension === dim && r.key === key);

/** Wilson 95% interval, written out independently of SQL */
function wilson(x, n) {
  const z = 1.96, c = (x + z * z / 2) / (n + z * z), h = (z * Math.sqrt(x * (n - x) / n + z * z / 4)) / (n + z * z);
  return [Math.max(0, c - h), Math.min(1, c + h)];
}

/**
 * A product in 40 orders 100 days before the anchor, 12 of them returned (online, 300,000 each); one customer has 6 of
 * them with 4 returned (a serial returner). Costs entered: courier 50,000 out, 30,000 back, gateway 2%.
 */
async function highReturnProduct() {
  return admin(async () => {
    await db.query(`INSERT INTO public.products (id, seller_id, sku, name, cost_price, sale_price, is_active)
      VALUES ($1, $2, 'RET-TEST', 'پیراهن آزمایشی', 150000, 300000, true)`, [PRODUCT, A]);
    await db.query(`INSERT INTO public.analytics_settings (seller_id, ship_cost_per_order, return_cost_per_order, payment_fee_pct)
      VALUES ($1, 50000, 30000, 2) ON CONFLICT (seller_id) DO UPDATE SET ship_cost_per_order = 50000, return_cost_per_order = 30000, payment_fee_pct = 2`, [A]);
    const custs = (await db.query('SELECT id FROM public.customers WHERE seller_id = $1 AND erased_at IS NULL ORDER BY id LIMIT 40', [A])).rows.map((r) => r.id);
    const ids = [];
    for (let k = 0; k < 40; k++) {
      const returned = k < 4 || (k >= 6 && k < 14);
      const inv = (await q1(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at, payment_method)
        VALUES ($1, $2, $3, $4, 300000, 300000, 150000, app.day_start($5::date - 100) + interval '12 hours', 'online') RETURNING id`,
      [A, k < 6 ? custs[0] : custs[k], `RET-${k}`, returned ? 'returned' : 'completed', SEED_ANCHOR])).id;
      await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
        VALUES ($1, $2, $3, 1, 300000, 150000, 150000)`, [A, inv, PRODUCT]);
      ids.push({ id: inv, returned });
    }
    return { ids, serial: custs[0] };
  });
}

test('Wilson 95% interval matches the formula; edge cases stay inside 0..1', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const [x, n] of [[0, 10], [3, 40], [12, 40], [40, 40], [1, 1000]]) {
      const r = await q1('SELECT app.wilson_lo($1, $2)::float8 AS lo, app.wilson_hi($1, $2)::float8 AS hi', [x, n]);
      const [lo, hi] = wilson(x, n);
      assert.ok(Math.abs(r.lo - lo) < 1e-6 && Math.abs(r.hi - hi) < 1e-6, `${x}/${n}`);
    }
    assert.equal((await q1('SELECT app.wilson_lo(0, 0) AS lo')).lo, null);
  });
});

test('the store\'s rate counts valid completed / returned orders of the window only (GR-08)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const all = await rates();
    const o = row(all, 'overall', 'all');
    const ind = await admin(() => q1(`SELECT count(*)::int AS n, count(*) FILTER (WHERE status = 'returned')::int AS x FROM public.invoices
      WHERE seller_id = $1 AND status IN ('completed', 'returned')
        AND purchased_at >= app.day_start($2::date - 365) AND purchased_at < app.day_start($2::date)`, [A, SEED_ANCHOR]));
    assert.deepEqual([o.orders, o.returned], [ind.n, ind.x]);
    assert.ok(ind.x > 0);
    assert.equal(Number(o.rate), Math.round((ind.x / ind.n) * 1e4) / 1e4);
    // cancelled, fraudulent and invalid orders never count: the payment split adds up to the store
    assert.equal(all.filter((r) => r.dimension === 'payment').reduce((a, r) => a + r.orders, 0), o.orders);
    assert.equal(all.filter((r) => r.dimension === 'discount').reduce((a, r) => a + r.returned, 0), o.returned);
    // the seed's clothing returns at the store's rate: nothing is called high on chance
    assert.ok(!all.some((r) => r.dimension === 'product' && r.verdict === 'high'));
    // costs not entered: 0
    assert.ok(all.every((r) => Number(r.return_cost) === 0));
  });
});

test('a product returned far more than the store is high, with its cost; a serial returner is listed', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { serial } = await highReturnProduct();
    const all = await rates();
    const p = row(all, 'product', PRODUCT);
    assert.deepEqual([p.orders, p.returned, p.verdict, p.label], [40, 12, 'high', 'پیراهن آزمایشی']);
    const [lo, hi] = wilson(12, 40);
    assert.deepEqual([Number(p.lo), Number(p.hi)], [Math.round(lo * 1e4) / 1e4, Math.round(hi * 1e4) / 1e4]);
    const store = row(all, 'overall', 'all');
    assert.ok(lo > Number(store.rate), 'the interval is above the store\'s rate');
    // each return: courier out 50,000 + back 30,000 + 2% of 300,000 not refunded
    assert.equal(Number(p.return_cost), 12 * (50000 + 30000 + 6000));
    assert.equal(Number(row(all, 'payment', 'online').return_cost), 12 * 86000);
    // the customer's own orders of the window, counted independently (6 test orders, 4 returned, plus the seed's)
    const mine = await admin(() => q1(`SELECT count(*)::int AS n, count(*) FILTER (WHERE status = 'returned')::int AS x FROM public.invoices
      WHERE seller_id = $1 AND customer_id = $2 AND status IN ('completed', 'returned')
        AND purchased_at >= app.day_start($3::date - 365) AND purchased_at < app.day_start($3::date)`, [A, serial, SEED_ANCHOR]));
    const c = row(all, 'customer', serial);
    assert.deepEqual([c.orders, c.returned, c.verdict], [mine.n, mine.x, 'high']);
    assert.ok(mine.n >= 6 && mine.x >= 4);
    // customers are listed only when significant
    for (const r of all.filter((x) => x.dimension === 'customer')) {
      assert.ok(r.orders >= 3 && wilson(r.returned, r.orders)[0] > Number(store.rate));
    }
  });
});

test('reasons: any member records one for a returned order only; clearing deletes it; the analysis counts them; audited', async () => {
  await asClaims(db, tenant(A), async () => {
    const { ids } = await highReturnProduct();
    const ret = ids.filter((x) => x.returned).map((x) => x.id);
    const done = ids.find((x) => !x.returned).id;
    await db.query("SELECT public.set_return_reason($1, 'size_fit', 'دو سایز کوچک‌تر')", [ret[0]]);
    await db.query("SELECT public.set_return_reason($1, 'size_fit')", [ret[1]]);
    await db.query("SELECT public.set_return_reason($1, 'defective')", [ret[2]]);
    await expectSqlError(db, "SELECT public.set_return_reason($1, 'size_fit')", [done], 'P0002');
    await expectSqlError(db, "SELECT public.set_return_reason($1, 'colour')", [ret[3]], '23514');
    const p = row(await rates(), 'product', PRODUCT);
    assert.deepEqual(p.reasons, { size_fit: 2, defective: 1, unrecorded: 9 });
    await db.query('SELECT public.set_return_reason($1, NULL)', [ret[2]]);
    assert.deepEqual(row(await rates(), 'product', PRODUCT).reasons, { size_fit: 2, unrecorded: 10 });
    const audit = await admin(async () => (await db.query(`SELECT action FROM public.audit_log WHERE seller_id = $1 AND entity = 'return_reason'
      ORDER BY seq`, [A])).rows.map((x) => x.action));
    assert.deepEqual(audit.slice(-4), ['return_reason.created', 'return_reason.created', 'return_reason.created', 'return_reason.deleted']);
  });
  // another store's order is not found, and its reasons are invisible
  await asClaims(db, tenant(B), async () => {
    await expectSqlError(db, "SELECT public.set_return_reason($1, 'size_fit')", [seedUuid('test:not-B')], 'P0002');
    assert.equal((await q1('SELECT count(*)::int AS n FROM public.return_reasons WHERE seller_id <> $1', [B])).n, 0);
  });
});

test('import: the reason column (key or Persian label) is kept on a return, warned when unknown, dropped when no longer returned', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await admin(() => db.query(`INSERT INTO public.products (id, seller_id, sku, name, cost_price, sale_price, is_active)
      VALUES ($1, $2, 'RET-TEST', 'پیراهن آزمایشی', 150000, 300000, true)`, [PRODUCT, A]));
    const order = (no, status, reason) => ({ order_number: no, status, purchased_at: '2026-09-01T10:00:00Z', shipping_cost: 0, tax_amount: 0,
      ...(reason === undefined ? {} : { return_reason: reason }), items: [{ sku: 'RET-TEST', quantity: 1, unit_price: 300000 }] });
    const imp = async (rows) => (await q1('SELECT public.import_batch($1, $2, $3::jsonb) AS r', ['invoices', `t-${randomUUID()}`, JSON.stringify(rows)])).r;
    const reasonOf = async (no) => (await q1(`SELECT rr.reason, rr.source FROM public.return_reasons rr JOIN public.invoices i ON i.id = rr.invoice_id
      WHERE i.order_number = $1`, [no])) ?? null;
    const res = await imp([order('RR-1', 'مرجوعی', 'سایز'), order('RR-2', 'returned', 'not_as_described'), order('RR-3', 'returned', 'رنگ'),
      order('RR-4', 'completed', 'سایز')]);
    assert.deepEqual(await reasonOf('RR-1'), { reason: 'size_fit', source: 'import' });
    assert.deepEqual(await reasonOf('RR-2'), { reason: 'not_as_described', source: 'import' });
    assert.equal(await reasonOf('RR-3'), null);
    assert.equal(await reasonOf('RR-4'), null, 'a completed order has no return reason');
    const w = await q1("SELECT severity, value_preview FROM public.import_errors WHERE batch_id = $1 AND code = 'unknown_return_reason'", [res.batch_id]);
    assert.deepEqual(w, { severity: 'warning', value_preview: 'رنگ' });
    // the order turns out completed after all: its reason goes
    await imp([order('RR-1', 'completed')]);
    assert.equal(await reasonOf('RR-1'), null);
    // a later file without the column keeps a recorded reason
    await imp([order('RR-2', 'returned')]);
    assert.deepEqual(await reasonOf('RR-2'), { reason: 'not_as_described', source: 'import' });
  });
});
