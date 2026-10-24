// Migration 0109: what to buy this week; buying ahead only when the store's prices rise faster than the holding cost
// the owner entered; a cash limit takes needs first. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const rows = async (sql, params) => (await db.query(sql, params)).rows;
const plan = (cash = null) => rows('SELECT * FROM public.buy_plan($1::date, $2)', [SEED_ANCHOR, cash]);

/** prices of everything sold more than 30 days ago 6% lower each 30 days back: ~6%/month inflation */
async function inflate() {
  await asRole(db, 'none', () => db.query(`UPDATE public.invoice_items it SET unit_price = round(it.unit_price / power(1.06, (($2::date - (i.purchased_at AT TIME ZONE 'Asia/Tehran')::date) / 30)), 2)
    FROM public.invoices i WHERE i.seller_id = it.seller_id AND i.id = it.invoice_id AND it.seller_id = $1`, [A, SEED_ANCHOR]));
}
const setHolding = (pct) => db.query(`INSERT INTO public.analytics_settings (holding_cost_pct_month) VALUES ($1)
  ON CONFLICT (seller_id) DO UPDATE SET holding_cost_pct_month = EXCLUDED.holding_cost_pct_month`, [pct]);

test('without a holding cost nothing is bought ahead, and the page is told why', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await inflate();
    const p = await plan();
    assert.ok(p.every((l) => l.ahead_qty === 0));
    assert.ok(p.every((l) => l.evidence.no_ahead_reason === 'holding_cost_not_entered'));
    for (const l of p.filter((x) => x.need_qty > 0)) {
      const target = Number(l.weekly_demand) * (Number(l.evidence.cover_days) + 7) / 7;
      assert.ok(l.on_hand + l.need_qty >= target - 1e-6, `${l.sku}: need fills the cover`);
    }
  });
});

test('prices rising faster than holding: 1-2 months ahead with the saving; not when holding costs more', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await inflate();
    await setHolding(1);
    const p = await plan();
    const ahead = p.filter((l) => l.ahead_qty > 0);
    assert.ok(ahead.length > 0, 'something is worth buying ahead');
    for (const l of ahead) {
      assert.ok(Number(l.evidence.monthly_price_rise) > 0.015, 'π − h > 1.5% → 2 months');
      assert.equal(l.ahead_months, 2);
      assert.ok(Number(l.expected_saving) > 0);
      assert.notEqual(l.evidence.trend, 'down');
    }
    await setHolding(15);
    assert.ok((await plan()).every((l) => l.ahead_qty === 0), 'holding 15%/month is more than the price rise');
  });
});

test('a cash limit takes the needs first, then the best savings per toman', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await inflate();
    await setHolding(1);
    const all = await plan();
    const needCash = all.filter((l) => l.need_qty > 0).reduce((t, l) => t + l.need_qty * Number(l.unit_cost), 0);
    const tight = await plan(needCash);
    assert.ok(tight.filter((l) => l.need_qty > 0).every((l) => l.in_cash_limit), 'every need fits');
    assert.ok(tight.filter((l) => l.need_qty === 0).every((l) => !l.in_cash_limit), 'nothing ahead beyond the cash');
  });
});
