// Migration 0089: free-shipping threshold analysis (break-even share of near orders that must top up).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const analysis = async () => (await db.query("SELECT * FROM public.free_shipping_analysis($1::date, 180)", [SEED_ANCHOR])).rows;

test('each threshold matches an independent computation; break-even and verdict follow', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const orders = (await asRole(db, 'none', () => db.query(`SELECT (subtotal - discount_amount)::float8 AS v, shipping_cost::float8 AS fee, net_profit::float8 AS np
      FROM public.invoices WHERE seller_id = $1 AND status = 'completed'
        AND purchased_at >= app.day_start($2::date - 180) AND purchased_at < app.day_start($2::date)`, [A, SEED_ANCHOR]))).rows;
    const margin = orders.reduce((a, o) => a + o.np, 0) / orders.reduce((a, o) => a + o.v, 0);
    const rows = await analysis();
    assert.ok(rows.length >= 3);
    const per = 30 / 180;
    for (const r of rows) {
      const T = Number(r.threshold);
      assert.equal(T % 50000, 0);
      const above = orders.filter((o) => o.v >= T);
      const near = orders.filter((o) => o.v >= 0.8 * T && o.v < T);
      const lost = above.reduce((a, o) => a + o.fee, 0);
      const gain = near.reduce((a, o) => a + (T - o.v) * margin - o.fee, 0);
      assert.deepEqual([r.orders, r.orders_above, r.orders_near], [orders.length, above.length, near.length], `T=${T}`);
      assert.equal(Number(r.fees_lost), Math.round(lost * per));
      assert.ok(Math.abs(Number(r.gain_if_all) - gain * per) <= 1, `${r.gain_if_all} vs ${gain * per}`);
      if (gain > 0) assert.ok(Math.abs(Number(r.breakeven_share) - lost / gain) < 1e-3);
      assert.ok(Math.abs(Number(r.delta_at_50) - (0.5 * gain - lost) * per) <= 1);
      const want = gain <= 0 || lost > gain ? 'never_pays' : lost <= 0.25 * gain ? 'plausible' : 'needs_many_to_top_up';
      assert.equal(r.verdict, want, `T=${T}`);
    }
  });
});

test('cancelled orders never count (GR-08); a store that charges no fee already ships free', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await analysis();
    await asRole(db, 'none', () => db.query(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, total_amount, net_profit, shipping_cost, purchased_at)
      VALUES ($1, 'FS-CANCEL', 'cancelled', 99000000, 99050000, 0, 50000, app.day_start($2::date) - interval '10 days')`, [A, SEED_ANCHOR]));
    assert.deepEqual(await analysis(), before);
    await asRole(db, 'none', () => db.query('UPDATE public.invoices SET shipping_cost = 0 WHERE seller_id = $1', [A]));
    const free = await analysis();
    assert.ok(free.length > 0 && free.every((r) => r.verdict === 'already_free' && r.orders_paying_fee === 0));
  });
});
