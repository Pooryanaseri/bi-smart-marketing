// Migration 0132: «سؤال طلایی صندوق» — one profitable add-on per product from the basket analysis; whether the sale
// took it is read from the invoice, not from the client. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('rules: one add-on per product, sold above cost, confident and from a sample that passed the analysis', async () => {
  await asClaims(db, tenant(A), async () => {
    const rows = (await db.query('SELECT * FROM public.till_addon_rules()')).rows;
    assert.ok(rows.length > 0);
    assert.equal(new Set(rows.map((r) => r.antecedent_id)).size, rows.length, 'one per product');
    for (const r of rows) {
      assert.ok(Number(r.confidence) >= 0.2 && Number(r.unit_profit) > 0 && r.sample_size > 0);
      assert.notEqual(r.antecedent_id, r.product_id);
    }
  });
});

test('accepted is what the invoice holds; another store\'s product is ignored; once per invoice', async () => {
  await asClaims(db, tenant(A), async () => {
    const [rule] = (await db.query('SELECT * FROM public.till_addon_rules()')).rows;
    const inv = (await db.query(`INSERT INTO public.invoices (customer_id, order_number, status, total_amount, purchased_at)
      VALUES (NULL, 'TA-1', 'completed', 100, now()) RETURNING id`)).rows[0].id;
    await db.query(`INSERT INTO public.invoice_items (invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
      VALUES ($1, $2, 1, 100, 0, 50, 50)`, [inv, rule.antecedent_id]);
    const other = (await db.query('SELECT id FROM public.products WHERE is_active AND id <> $1 AND id <> $2 LIMIT 1', [rule.antecedent_id, rule.product_id])).rows[0].id;
    const foreign = (await db.query('SELECT id FROM public.products LIMIT 0')).rows[0];
    void foreign;
    const shown = [{ antecedent: rule.antecedent_id, product: rule.product_id }, { antecedent: rule.antecedent_id, product: other }];
    // the client says nothing about acceptance: the sale holds the antecedent only -> not accepted
    assert.equal((await db.query('SELECT public.record_till_addons($1, $2) AS n', [inv, JSON.stringify(shown)])).rows[0].n, 2);
    assert.equal((await db.query('SELECT public.record_till_addons($1, $2) AS n', [inv, JSON.stringify(shown)])).rows[0].n, 0, 'once');
    const acc = (await db.query('SELECT bool_or(accepted) AS a FROM public.till_addons WHERE invoice_id = $1', [inv])).rows[0].a;
    assert.equal(acc, false);
    const r = (await db.query('SELECT public.till_addon_results(30) AS r')).rows[0].r;
    assert.ok(r.shown >= 2);
    await expectSqlError(db, 'SELECT public.record_till_addons($1, $2)', ['00000000-0000-0000-0000-000000000000', '[]'], 'P0002');
  });
  const bProduct = (await db.query('SELECT id FROM public.products WHERE seller_id = $1 LIMIT 1', [B])).rows[0].id;
  await asClaims(db, tenant(A), async () => {
    const inv = (await db.query(`INSERT INTO public.invoices (order_number, status, total_amount, purchased_at) VALUES ('TA-2', 'completed', 1, now()) RETURNING id`)).rows[0].id;
    const n = (await db.query('SELECT public.record_till_addons($1, $2) AS n', [inv, JSON.stringify([{ antecedent: bProduct, product: bProduct }])])).rows[0].n;
    assert.equal(n, 0, 'another store\'s product is not recorded');
  });
});
