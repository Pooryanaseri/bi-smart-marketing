// «اگر…»: the what-if arithmetic (src/lib/whatif.mjs) and its baseline (migration 0150).
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { whatIf } from '../src/lib/whatif.mjs';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf, tenant } from './helpers.mjs';

const base = { revenue: 100_000_000, net_profit: 20_000_000, orders: 200, margin: 0.2, first_order_profit: 80_000, returning_profit: 12_000_000, hand_discount: 3_000_000 };

test('each lever with its own numbers; the total against the goal', () => {
  const r = whatIf(base, { price: 5, newBuyers: 50, repeat: 10, basket: 10, discount: 50 }, 30_000_000);
  const g = Object.fromEntries(r.levers.map((l) => [l.key, l.gain]));
  assert.deepEqual(g, { price: 5_000_000, newBuyers: 4_000_000, repeat: 1_200_000, basket: 2_000_000, discount: 1_500_000 });
  assert.equal(r.added, 13_700_000);
  assert.equal(r.month, 33_700_000);
  assert.ok(Math.abs(r.goalPct - 33.7 / 30) < 1e-9);
  assert.equal(r.gap, 0);
  // 5% dearer at a 20% margin: 0.05 / 0.25 = 20% fewer units would cancel it
  assert.ok(Math.abs(r.levers[0].breakEvenDrop - 0.2) < 1e-9);
});

test('bounded inputs; nothing asked, nothing added; no first-order profit falls back to profit per order', () => {
  const r = whatIf(base, { price: 500, newBuyers: -3, repeat: Number.NaN });
  assert.equal(r.input.price, 30);
  assert.equal(r.input.newBuyers, 0);
  assert.equal(r.levers.length, 1);
  assert.equal(whatIf(base, {}).added, 0);
  const f = whatIf({ ...base, first_order_profit: null }, { newBuyers: 10 });
  assert.equal(f.levers[0].gain, 10 * 100_000);
  assert.equal(whatIf(base, {}, null).goalPct, null);
});

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());

test('the baseline: the last 90 days as one month, valid invoices only, per store', async () => {
  const b = await asClaims(db, ownerOf(A), async () => (await db.query("SELECT public.whatif_baseline('2026-10-01') AS b")).rows[0].b);
  const want = await asClaims(db, tenant(A), async () => (await db.query(`SELECT round(coalesce(sum(net_profit), 0) / 3) AS np, round(coalesce(sum(total_amount), 0) / 3) AS rev
    FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= app.day_start('2026-10-01'::date - 89) AND purchased_at < app.day_start('2026-10-02')`)).rows[0]);
  assert.equal(Number(b.net_profit), Number(want.np));
  assert.equal(Number(b.revenue), Number(want.rev));
  assert.equal(b.days, 90);
  const other = await asClaims(db, tenant(B), async () => (await db.query("SELECT public.whatif_baseline('2026-10-01') AS b")).rows[0].b);
  assert.ok(Number(b.revenue) === 0 || Number(other.revenue) !== Number(b.revenue) || Number(other.orders) !== Number(b.orders), 'each store its own');
});
