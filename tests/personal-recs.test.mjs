// Migration 0048: personal recommendations (item-item cosine over customers' histories). Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (s) => ({ sub: '00000000-0000-0000-0000-00000000a0b1', role: 'authenticated', seller_id: s });
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const refresh = async (seller) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
  const r = await asRole(db, 'app_worker', async () => (await q1('SELECT public.refresh_product_similarity($1::date) AS r', [SEED_ANCHOR])).r);
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
  return r;
};

test('similarity equals an independent cosine over buyers (valid completed invoices before the day), worker only', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT public.refresh_product_similarity($1::date)', [SEED_ANCHOR], '42501');
    const r = await refresh(A);
    assert.ok(r.pairs > 0);
    const buys = (await db.query(`SELECT DISTINCT i.customer_id, it.product_id FROM public.v_valid_invoices i
      JOIN public.invoice_items it ON it.invoice_id = i.id WHERE i.status = 'completed' AND i.customer_id IS NOT NULL
        AND i.purchased_at < app.day_start($1::date)`, [SEED_ANCHOR])).rows;
    const by = new Map();
    for (const b of buys) { if (!by.has(b.product_id)) by.set(b.product_id, new Set()); by.get(b.product_id).add(b.customer_id); }
    const rows = (await db.query('SELECT product_a, product_b, co_customers, similarity FROM public.product_similarity')).rows;
    assert.equal(rows.length, r.pairs);
    for (const x of rows.slice(0, 40)) {
      const a = by.get(x.product_a), b = by.get(x.product_b);
      const co = [...a].filter((c) => b.has(c)).length;
      assert.equal(x.co_customers, co);
      assert.equal(Number(x.similarity), Number((co / Math.sqrt(a.size * b.size)).toFixed(6)));
    }
    const ev = await q1('SELECT metrics, validated FROM public.recommendation_evaluations WHERE as_of = $1', [SEED_ANCHOR]);
    assert.equal(ev.validated, Number(ev.metrics.test_customers) >= 20 && Number(ev.metrics.hit_rate_personal) >= Number(ev.metrics.hit_rate_popularity));
  });
});

test('recommendations: not already bought, active and in stock, with the reason; isolated per seller', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await refresh(A);
    const c = (await q1(`SELECT customer_id FROM public.customer_rfm($1::date) WHERE lifetime_orders >= 2 ORDER BY customer_id LIMIT 1`, [SEED_ANCHOR])).customer_id;
    const recs = (await db.query('SELECT * FROM public.personal_recommendations($1, $2::date, 5)', [c, SEED_ANCHOR])).rows;
    const owned = new Set((await db.query(`SELECT DISTINCT it.product_id FROM public.v_valid_invoices i JOIN public.invoice_items it ON it.invoice_id = i.id
      WHERE i.customer_id = $1 AND i.status = 'completed' AND i.purchased_at < app.day_start($2::date)`, [c, SEED_ANCHOR])).rows.map((r) => r.product_id));
    assert.ok(recs.length > 0, 'the seed customer has similar products to recommend');
    for (const r of recs) {
      assert.ok(!owned.has(r.product_id), 'never a product already bought');
      assert.ok(r.on_hand > 0 && r.because_product && r.co_customers >= 2);
    }
    const scores = recs.map((r) => Number(r.score));
    assert.deepEqual(scores, [...scores].sort((x, y) => y - x));
    // out of stock -> not recommended
    await asRole(db, 'none', () => db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at)
      VALUES ($1, $2, 'adjustment', -($3::integer), app.day_start($4::date) - interval '1 hour')`, [A, recs[0].product_id, recs[0].on_hand, SEED_ANCHOR]));
    const after = (await db.query('SELECT product_id FROM public.personal_recommendations($1, $2::date, 5)', [c, SEED_ANCHOR])).rows;
    assert.ok(!after.some((r) => r.product_id === recs[0].product_id));
  });
  await asClaims(db, tenant(B), async () => {
    assert.equal((await db.query('SELECT 1 FROM public.product_similarity WHERE seller_id = $1', [A])).rowCount, 0);
  });
});
