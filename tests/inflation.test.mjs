// Migration 0097: the store's own price index by 30-day period, sales in today's toman, and RFM amounts deflated when
// the owner turns it on. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';
import { realGrowth } from '../src/modules/kpi/real-growth.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const rows = async (sql, params) => (await db.query(sql, params)).rows;
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const sales = () => rows('SELECT period, revenue::float8 r, real_revenue::float8 rr, matched, price_change::float8 c, to_today::float8 t FROM public.real_sales_by_period($1::date, 14)', [SEED_ANCHOR]);

/** prices of everything sold before the last 90 days set 20% lower: as if prices rose 25% three periods ago */
async function inflate() {
  await asRole(db, 'none', () => db.query(`UPDATE public.invoice_items it SET unit_price = round(it.unit_price / 1.25, 2)
    FROM public.invoices i WHERE i.seller_id = it.seller_id AND i.id = it.invoice_id AND it.seller_id = $1
      AND i.purchased_at < ($2::date - 89)::timestamptz`, [A, SEED_ANCHOR]));
}

test('flat prices: the index stays at 1 and real sales equal sales', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const s = await sales();
    assert.equal(s.length, 15);
    assert.ok(s.every((x) => x.t === 1 && x.rr === Math.round(x.r)));
    assert.equal(s.find((x) => x.period === 0).c, null, 'the latest period has no newer one');
  });
});

test('a price rise is measured from the store\'s own products and chained to today', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await inflate();
    const s = await sales();
    const step = s.find((x) => x.period === 3);
    assert.ok(step.matched >= 3);
    assert.ok(Math.abs(step.c - 0.25) < 0.01, `period 3 -> 2: +25% (${step.c})`);
    for (const x of s) assert.ok(Math.abs(x.t - (x.period >= 3 ? 1.25 : 1)) < 0.01, `period ${x.period}: ${x.t}`);
    const old = s.find((x) => x.period === 10);
    assert.ok(Math.abs(old.rr - old.r * old.t) <= 1);
  });
});

test('RFM: off counts toman as recorded; on counts past spend in today\'s toman', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await inflate();
    const m = async () => Object.fromEntries((await rows('SELECT customer_id, monetary::float8 m, evidence FROM public.customer_rfm($1::date)', [SEED_ANCHOR]))
      .map((r) => [r.customer_id, r]));
    const off = await m();
    await db.query('INSERT INTO public.analytics_settings (inflation_adjust) VALUES (true) ON CONFLICT (seller_id) DO UPDATE SET inflation_adjust = true');
    const on = await m();
    let raised = 0;
    for (const [id, r] of Object.entries(off)) {
      assert.ok(on[id].m >= r.m - 0.01, id);
      if (on[id].m > r.m + 1) raised++;
    }
    assert.ok(raised > 0, 'older spend counts more in today\'s toman');
    assert.equal(Object.values(on)[0].evidence.thresholds.inflation_adjusted, true);
    assert.equal(Object.values(off)[0].evidence.thresholds.inflation_adjusted, false);
    const audited = await asRole(db, 'none', async () => (await q1(`SELECT after ->> 'inflation_adjust' AS v FROM public.audit_log
      WHERE seller_id = $1 AND entity = 'analytics_settings' ORDER BY seq DESC LIMIT 1`, [A])).v);
    assert.equal(audited, 'true');
  });
});

test('real growth: the last 90 days against the same 90 days a year earlier', () => {
  const rows = Array.from({ length: 15 }, (_, p) => ({ period: p, period_end: '', revenue: 100, real_revenue: p >= 3 ? 125 : 100, matched: 5, price_change: p === 3 ? 0.25 : 0, to_today: p >= 3 ? 1.25 : 1 }));
  const g = realGrowth(rows);
  assert.equal(g.nominal, 0);
  assert.ok(Math.abs(g.real - (300 / 375 - 1)) < 1e-9, 'flat in toman is a 20% fall in real terms');
  assert.ok(Math.abs(g.priceRise - 0.25) < 1e-9);
  assert.equal(realGrowth(rows.map((r) => (r.period >= 12 ? { ...r, revenue: 0, real_revenue: 0 } : r))), null, 'no year of sales yet');
});
