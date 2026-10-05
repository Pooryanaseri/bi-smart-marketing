// Migration 0018: PDF §6 inventory rules. Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const inv = async (sku) => (await db.query('SELECT * FROM public.inventory_intelligence($1::date) WHERE sku = $2', [SEED_ANCHOR, sku])).rows[0];

test('dead stock defaults to 90 days without a sale (PDF §6)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await inv('NG-P06');
    assert.equal(r.evidence.thresholds.dead_stock_days, 90);
    assert.equal(r.is_dead_stock, r.on_hand > 0 && r.days_no_sale >= 90);
  });
});

test('restock fires when stock reaches the reorder point, never for dead stock', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const steady = await inv('NG-P01');
    assert.equal(steady.needs_restock, false, 'precondition: no cover alert');
    await db.query("UPDATE public.products SET reorder_point = $1 WHERE sku = 'NG-P01'", [steady.on_hand]);
    const after = await inv('NG-P01');
    assert.equal(after.needs_restock, true);
    const rule = after.evidence.rules.find((x) => x.rule === 'restock_alert');
    assert.deepEqual([rule.by_reorder_point, rule.by_cover], [true, false]);
    await db.query("UPDATE public.products SET reorder_point = 100000 WHERE sku = 'NG-P06'");
    const dead = await inv('NG-P06');
    assert.deepEqual([dead.is_dead_stock, dead.needs_restock], [true, false]);
  });
});

test('stock value = on hand x cost price', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = await inv('NG-P06');
    const { cost_price } = (await db.query("SELECT cost_price FROM public.products WHERE sku = 'NG-P06'")).rows[0];
    assert.equal(Number(r.evidence.values.stock_value), Math.round(Math.max(r.on_hand, 0) * Number(cost_price)));
  });
});
