// Migration 0170: three more tools in the profit goal's plan — pre-orders reserved (one-off), bundles waiting for the
// owner (monthly), wholesale hand discounts beyond the first tier (monthly) — each by its stated formula, in the totals,
// and none without data. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const levers = async () => (await q1('SELECT public.goal_levers($1::date) AS g', [SEED_ANCHOR])).g;
const lever = (g, key) => g.levers.find((l) => l.key === key);
const asSuper = async (fn) => { await db.query('RESET ROLE'); try { return await fn(); } finally { await db.query('SET LOCAL ROLE authenticated'); } };
const near = (a, b, why) => assert.ok(Math.abs(Number(a) - Number(b)) <= Math.max(2, Math.abs(Number(b)) * 0.001), `${why}: ${a} vs ${b}`);

test('without pre-orders, proposed bundles or wholesale buyers: the three tools add nothing', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const g = await levers();
    for (const k of ['preorders', 'bundles', 'wholesale']) {
      const l = lever(g, k);
      assert.ok(l, k);
      assert.equal(l.basis, 'none', k);
      assert.equal(Number(l.monthly) + Number(l.once ?? 0), 0, k);
    }
  });
});

test('pre-orders: units reserved for items on their way × price × the store margin × 50%, one-off', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await levers();
    await asSuper(async () => {
      const p = (await q1(`INSERT INTO public.preorders (seller_id, title, price, arrival_date, idempotency_key)
        VALUES ($1, 'کاپشن آزمون', 500000, $2::date + 10, $3) RETURNING id`, [A, SEED_ANCHOR, randomUUID()])).id;
      const late = (await q1(`INSERT INTO public.preorders (seller_id, title, price, arrival_date, idempotency_key)
        VALUES ($1, 'رسیده قدیمی', 900000, $2::date - 30, $3) RETURNING id`, [A, SEED_ANCHOR, randomUUID()])).id;
      for (const [id, phone, qty] of [[p, '+989120000101', 3], [p, '+989120000102', 2], [late, '+989120000103', 4]]) {
        await db.query('INSERT INTO public.preorder_reservations (seller_id, preorder_id, phone, quantity) VALUES ($1, $2, $3, $4)', [A, id, phone, qty]);
      }
    });
    const g = await levers();
    const l = lever(g, 'preorders');
    assert.deepEqual([l.basis, l.units, l.people, l.items], ['assumed', 5, 2, 1]);   // the item that arrived a month ago is left out
    const margin = Number(g.profit_90) / Number(g.revenue_90);
    near(l.once, 5 * 500000 * margin * 0.5, 'once');
    near(g.once_total, Number(before.once_total) + Number(l.once), 'once_total');
    assert.equal(Number(g.monthly_total), Number(before.monthly_total));
  });
});

test('bundles waiting for the owner: ΔNetProfit at half the unproven cap, per month; approval leaves the tool', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = (await db.query(`SELECT * FROM public.bundle_candidates($1::date) WHERE recommendation = 'discount_bundle'
      ORDER BY antecedent_sku, consequent_sku LIMIT 1`, [SEED_ANCHOR])).rows[0];
    assert.ok(c, 'the dev data has a discount bundle candidate');
    const r = (await q1('SELECT public.propose_bundle($1::date, $2, $3, $4, $5) AS r',
      [SEED_ANCHOR, c.antecedent_product_id, c.consequent_product_id, c.recommended_discount_pct, randomUUID()])).r;
    const cap = Number((await q1('SELECT unproven_uplift_cap_pp FROM public.messaging_settings')).unproven_uplift_cap_pp) / 100;
    const e = c.evidence, d = Number(c.recommended_discount_pct) / 100;
    const delta = (u) => (Number(e.c) + u) * (Number(e.m_b) - d * Number(e.p_b)) - Number(e.c) * Number(e.m_b);
    const perWeek = Number(e.expected_delta_4_weeks_at_cap) / 4 / delta(cap);
    const want = Math.max(perWeek * delta(cap / 2) * 30 / 7, 0);
    const liveBefore = Number(lever(await levers(), 'bundles').live);
    const l = lever(await levers(), 'bundles');
    assert.equal(l.proposed, 1);
    near(l.monthly, Math.round(want), 'monthly');
    assert.equal(l.basis, want > 0 ? 'assumed' : 'none');
    await db.query('SELECT public.decide_bundle($1, $2, NULL)', [r.bundle_id, 'approve']);
    const after = lever(await levers(), 'bundles');
    assert.deepEqual([after.proposed, after.live, Number(after.monthly)], [0, liveBefore + 1, 0]);   // approved: it is in the store's own profit now
  });
});

test('wholesale: hand discounts beyond the first tier (else 5%), per month, half kept', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asSuper(async () => {
      for (const code of ['NG-C006', 'NG-C005', 'NG-C003']) {
        await db.query(`UPDATE public.customer_market_segments SET market_segment = 'wholesaler'
          WHERE seller_id = $1 AND customer_id = (SELECT id FROM public.customers WHERE seller_id = $1 AND code = $2)`, [A, code]);
      }
    });
    const ev = (await q1('SELECT public.wholesale_evidence($1::date) AS e', [SEED_ANCHOR])).e;
    assert.ok(Number(ev.hand_discount) > 0);
    const want = (tier) => Math.round(Math.max(Number(ev.hand_discount) - tier / 100 * (Number(ev.revenue) + Number(ev.hand_discount)), 0) / 6 * 0.5);
    let l = lever(await levers(), 'wholesale');
    assert.deepEqual([l.tiers_set, Number(l.tier_pct), l.buyers], [false, 5, Number(ev.buyers)]);
    near(l.monthly, want(5), 'monthly at the suggested 5%');
    // the store's own tiers: its first tier is the line
    await asSuper(() => db.query(`INSERT INTO public.wholesale_settings (seller_id, tiers) VALUES ($1, '[{"min_units": 10, "discount_pct": 2}, {"min_units": 20, "discount_pct": 6}]')
      ON CONFLICT (seller_id) DO UPDATE SET tiers = EXCLUDED.tiers`, [A]));
    l = lever(await levers(), 'wholesale');
    assert.deepEqual([l.tiers_set, Number(l.tier_pct)], [true, 2]);
    near(l.monthly, want(2), 'monthly at the store\'s first tier');
  });
});
