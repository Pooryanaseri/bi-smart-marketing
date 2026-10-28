// Migration 0149: «قیمت عمده» — volume tiers that never go under the floor margin; a pro-forma by total units.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const TIERS = JSON.stringify([{ min_units: 12, discount_pct: 10 }, { min_units: 6, discount_pct: 5 }]);

test('the unit price: discounted, rounded, never under the floor or over the sale price', async () => {
  const p = async (...a) => Number((await db.query('SELECT app.wholesale_unit_price($1::numeric, $2::numeric, $3::numeric, $4::numeric) AS p', a)).rows[0].p);
  assert.equal(await p(110000, 60000, 5, 15), 105000);          // 104,500 → 105,000
  assert.equal(await p(110000, 100000, 10, 15), 110000);        // floor 115,000 is above the sale price: no discount at all
  assert.equal(await p(110000, 90000, 10, 15), 104000);         // 99,000 asked, floor 103,500 → 104,000
  assert.equal(await p(1000, 500, 10, 0), 900);
});

test('owner only; tiers sorted and checked; staff and other stores cannot set them', async () => {
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, 'SELECT public.set_wholesale_settings(15, $1::jsonb)', [TIERS], '42501');
    await expectSqlError(db, "INSERT INTO public.wholesale_settings (seller_id, tiers) VALUES ($1, '[]')", [A], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, `SELECT public.set_wholesale_settings(15, '[{"min_units":6,"discount_pct":10},{"min_units":12,"discount_pct":5}]')`, [], '22023');
    await expectSqlError(db, `SELECT public.set_wholesale_settings(15, '[{"min_units":1,"discount_pct":5}]')`, [], '22023');
    await expectSqlError(db, `SELECT public.set_wholesale_settings(15, '[{"min_units":6,"discount_pct":80}]')`, [], '22023');
    await expectSqlError(db, `SELECT public.set_wholesale_settings(-1, '[{"min_units":6,"discount_pct":5}]')`, [], '22023');
    await db.query('SELECT public.set_wholesale_settings(15, $1::jsonb)', [TIERS]);
    const s = (await db.query('SELECT tiers, min_margin_pct FROM public.wholesale_settings')).rows[0];
    assert.deepEqual(s.tiers.map((t) => t.min_units), [6, 12], 'stored in order');
    assert.equal(Number(s.min_margin_pct), 15);
    const audit = (await db.query("SELECT count(*)::int AS n FROM public.audit_log WHERE entity = 'wholesale_settings'")).rows[0].n;
    assert.ok(audit >= 1, 'audited');
  });
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await db.query('SELECT count(*)::int AS n FROM public.wholesale_settings WHERE seller_id = $1', [A])).rows[0].n, 0, 'B sees none of A\'s tiers');
    await expectSqlError(db, 'SELECT public.wholesale_quote($1::jsonb)', [JSON.stringify([{ product_id: A, qty: 1 }])], 'P0002');
  });
});

test('price list and pro-forma: tier by total units, every line above cost and the floor', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.set_wholesale_settings(15, $1::jsonb)', [TIERS]);
    const list = (await db.query('SELECT * FROM public.wholesale_price_list()')).rows;
    assert.ok(list.length > 0);
    for (const r of list) {
      assert.ok(Number(r.price) <= Number(r.sale_price), 'never above the sale price');
      assert.ok(Number(r.price) >= Math.ceil(Number(r.cost) * 1.15) || Number(r.price) === Number(r.sale_price), 'never under the floor');
      assert.ok(Number(r.unit_profit) > 0);
    }
    const [p1, p2] = [...new Set(list.map((r) => r.product_id))];
    const q = (await db.query('SELECT public.wholesale_quote($1::jsonb) AS q', [JSON.stringify([{ product_id: p1, qty: 4 }, { product_id: p2, qty: 3 }])])).rows[0].q;
    assert.equal(q.units, 7);
    assert.equal(q.tier, 1, '7 units: the 6+ tier');
    assert.deepEqual(q.next, { min_units: 12, discount_pct: 10, more_units: 5 });
    assert.equal(q.missing, 0);
    const want = list.find((r) => r.product_id === p1 && r.tier === 1);
    assert.equal(Number(q.lines[0].price), Number(want.price));
    assert.equal(Number(q.total), q.lines.reduce((s, l) => s + Number(l.amount), 0));
    assert.ok(Number(q.profit) > 0 && Number(q.total) <= Number(q.retail_total));
    const small = (await db.query('SELECT public.wholesale_quote($1::jsonb) AS q', [JSON.stringify([{ product_id: p1, qty: 2 }])])).rows[0].q;
    assert.equal(small.tier, null, 'under the first tier: retail price');
    assert.equal(Number(small.lines[0].price), Number(small.lines[0].retail));
    await expectSqlError(db, 'SELECT public.wholesale_quote($1::jsonb)', [JSON.stringify([{ product_id: p1, qty: 0 }])], '22023');
    const ev = (await db.query("SELECT public.wholesale_evidence('2026-10-01') AS e")).rows[0].e;
    assert.equal(ev.days, 180);
    assert.ok(typeof ev.rule === 'string');
  });
});
