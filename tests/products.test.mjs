// Migration 0123: the products page — the owner adds and edits; staff see the list without costs; the purchase cost of
// a product with stock stays with the books. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const save = async (id, p) => (await q1('SELECT public.product_save($1, $2) AS id', [id, JSON.stringify(p)])).id;

test('owner adds a product with category and stock, edits it, retires it; every change audited', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const id = await save(null, { name: 'کلاه بافتنی آزمون', sku: 'kb 01', category: 'زمستانی آزمون', sale_price: '۲۵۰٬۰۰۰', cost_price: 150000, stock: 6, reorder_point: 2 });
    let r = await q1('SELECT * FROM public.product_list($1, false)', ['کلاه بافتنی آزمون']);
    assert.deepEqual([r.sku, r.category, Number(r.sale_price), Number(r.cost_price), r.on_hand, r.reorder_point], ['KB-01', 'زمستانی آزمون', 250000, 150000, 6, 2]);
    // with stock on hand the books keep the cost; the price and name can change
    await expectSqlError(db, 'SELECT public.product_save($1, $2)', [id, JSON.stringify({ name: 'کلاه بافتنی آزمون', sale_price: 250000, cost_price: 1 })], '22023');
    await save(id, { name: 'کلاه بافتنی نرم آزمون', sku: 'KB-01', sale_price: 270000, is_active: true });
    r = await q1('SELECT * FROM public.product_list($1, false)', ['نرم']);
    assert.deepEqual([r.name, Number(r.sale_price), Number(r.cost_price), r.category], ['کلاه بافتنی نرم آزمون', 270000, 150000, 'زمستانی آزمون']);
    await save(id, { name: 'کلاه بافتنی نرم آزمون', sale_price: 270000, is_active: false });
    assert.equal((await db.query("SELECT 1 FROM public.product_list('نرم', false)")).rowCount, 0);
    assert.equal((await db.query("SELECT 1 FROM public.product_list('نرم', true)")).rowCount, 1);
    assert.ok((await q1("SELECT count(*)::int AS n FROM public.audit_log WHERE entity_id = $1 AND action IN ('product.created', 'product.updated')", [id])).n >= 3);
    // a code another product has, an empty price, a duplicate active name
    const other = (await q1("SELECT sku FROM public.products WHERE id <> $1 LIMIT 1", [id])).sku;
    await expectSqlError(db, 'SELECT public.product_save($1, $2)', [id, JSON.stringify({ name: 'x y', sku: other, sale_price: 1 })], '23505');
    await expectSqlError(db, 'SELECT public.product_save(NULL, $1)', [JSON.stringify({ name: 'بدون قیمت', cost_price: 1 })], '22023');
    const named = (await q1('SELECT name FROM public.products WHERE is_active LIMIT 1')).name;
    await expectSqlError(db, 'SELECT public.product_save(NULL, $1)', [JSON.stringify({ name: named, sale_price: 2, cost_price: 1 })], '23505');
  });
});

test('staff see the list without costs and cannot save; another store sees nothing of it', async () => {
  await asClaims(db, tenant(A), async () => {
    const rows = (await db.query('SELECT * FROM public.product_list(NULL, true)')).rows;
    assert.ok(rows.length > 0);
    assert.ok(rows.every((r) => r.cost_price === null));
    await expectSqlError(db, 'SELECT public.product_save(NULL, $1)', [JSON.stringify({ name: 'کالای کارمند', sale_price: 2, cost_price: 1 })], '42501');
  });
  await asClaims(db, tenant(B), async () => {
    const ids = (await db.query('SELECT id FROM public.product_list(NULL, true)')).rows.map((r) => r.id);
    const leak = (await db.query('SELECT count(*)::int AS n FROM public.products WHERE id = ANY($1) AND seller_id <> $2', [ids, B])).rows[0].n;
    assert.equal(leak, 0);
  });
});
