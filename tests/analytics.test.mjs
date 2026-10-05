// GR-08 (valid invoices only) and GR-09 (explainable rules) for both engines.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { buildDataset, SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, tenant } from './helpers.mjs';

const SELLERS = { negarin: seedUuid('seller:negarin'), arian: seedUuid('seller:arian') };
const DAY = 86_400_000;
// Analysis days end at 00:00 Tehran (migration 0013; Iran has no DST).
const CUTOFF = Date.parse(`${SEED_ANCHOR}T00:00:00+03:30`);
const ds = buildDataset();
let db;
const inventory = {};
const rfm = {};

before(async () => {
  db = client();
  await db.connect();
  for (const [key, id] of Object.entries(SELLERS)) {
    await asClaims(db, tenant(id), async () => {
      inventory[key] = (await db.query('SELECT * FROM public.inventory_intelligence($1::date)', [SEED_ANCHOR])).rows;
      rfm[key] = (await db.query('SELECT * FROM public.customer_rfm($1::date)', [SEED_ANCHOR])).rows;
    });
  }
});
after(() => db.end());

test('v_valid_invoices excludes exactly cancelled / fraudulent / invalid', async () => {
  const { rows: [r] } = await db.query(`
    SELECT (SELECT count(*) FROM public.v_valid_invoices)::int AS valid,
           (SELECT count(*) FROM public.invoices WHERE status IN ('completed', 'returned'))::int AS expected,
           (SELECT count(*) FROM public.v_valid_invoices WHERE status IN ('cancelled', 'fraudulent', 'invalid'))::int AS leaked,
           (SELECT count(*) FROM public.invoices WHERE status IN ('cancelled', 'fraudulent', 'invalid'))::int AS negatives`);
  assert.equal(r.leaked, 0);
  assert.equal(r.valid, r.expected);
  assert.ok(r.negatives >= 6, 'seed must contain negative invoices to make this test meaningful');
});

test('inventory: velocity equals completed valid sales in the window (negatives ignored)', () => {
  const invById = new Map(ds.invoices.map((i) => [i.id, i]));
  for (const key of Object.keys(SELLERS)) {
    for (const row of inventory[key]) {
      const units = ds.invoice_items
        .filter((it) => it.product_id === row.product_id)
        .filter((it) => {
          const inv = invById.get(it.invoice_id);
          const t = Date.parse(inv.purchased_at);
          return inv.status === 'completed' && t >= CUTOFF - row.window_days * DAY && t < CUTOFF;
        })
        .reduce((a, it) => a + it.quantity, 0);
      assert.equal(row.units_sold_window, units, `${row.sku} units`);
      assert.equal(Number(row.velocity), Math.round((units / row.window_days) * 1e4) / 1e4, `${row.sku} velocity`);
    }
  }
});

test('inventory: archetype scenarios produce the expected signals', () => {
  for (const key of Object.keys(SELLERS)) {
    for (const row of inventory[key]) {
      const { archetype } = ds.expectations.products[row.product_id];
      if (archetype === 'dead' || archetype === 'never_sold') assert.equal(row.is_dead_stock, true, `${row.sku} dead`);
      if (archetype === 'fast_low') {
        assert.equal(row.needs_restock, true, `${row.sku} restock`);
        assert.equal(row.trend, 'up', `${row.sku} trend`);
      }
    }
  }
});

test('inventory: every flag is reproducible from its own evidence', () => {
  for (const key of Object.keys(SELLERS)) {
    for (const row of inventory[key]) {
      const t = row.evidence.thresholds;
      const v = row.evidence.values;
      const vel = Number(row.velocity);
      const dead = row.on_hand > 0 && row.days_no_sale >= t.dead_stock_days;
      const restock = vel > 0 && (row.on_hand <= 0 || Number(row.days_of_cover) <= t.restock_cover_days) && ['up', 'flat'].includes(row.trend);
      const low = row.on_hand > 0 && !dead && t.low_velocity_cutoff !== null && vel < Number(t.low_velocity_cutoff);
      assert.equal(row.is_dead_stock, dead, `${row.sku} dead`);
      assert.equal(row.needs_restock, restock, `${row.sku} restock`);
      assert.equal(row.is_low_velocity, low, `${row.sku} low`);
      assert.equal(v.on_hand, row.on_hand);
      for (const rule of row.evidence.rules) assert.ok(rule.condition.length > 0);
      if (vel === 0) assert.equal(row.days_of_cover, null, `${row.sku} DoC must be undefined at zero velocity`);
    }
  }
});

test('RFM: archetype customers land in the expected segment', () => {
  const expected = { new: ['New'], at_risk: ['At Risk'], churned: ['Churned'], oneoff_old: ['Churned'], vip: ['VIP', 'Opportunity'], opportunity: ['Opportunity', 'VIP'] };
  for (const key of Object.keys(SELLERS)) {
    for (const row of rfm[key]) {
      const { archetype, code, responder } = ds.expectations.customers[row.customer_id];
      if (responder) {
        // Came back after the winback campaign: recently active again, so no longer lost.
        assert.ok(!['Churned', 'At Risk'].includes(row.segment), `${code} (winback responder) got ${row.segment}`);
        continue;
      }
      assert.ok(expected[archetype].includes(row.segment), `${code} (${archetype}) got ${row.segment}`);
    }
    const vip = rfm[key].filter((r) => r.segment === 'VIP').length;
    assert.ok(vip > 0, `${key}: at least one VIP`);
  }
});

test('RFM: customers without valid purchases are excluded; negative invoices change nothing', () => {
  const invByCustomer = new Map();
  for (const i of ds.invoices) {
    if (!i.customer_id) continue;
    if (!invByCustomer.has(i.customer_id)) invByCustomer.set(i.customer_id, []);
    invByCustomer.get(i.customer_id).push(i);
  }
  for (const key of Object.keys(SELLERS)) {
    const byId = new Map(rfm[key].map((r) => [r.customer_id, r]));
    for (const c of ds.customers.filter((x) => x.seller_id === SELLERS[key])) {
      const completed = (invByCustomer.get(c.id) ?? []).filter((i) => i.status === 'completed');
      const row = byId.get(c.id);
      if (completed.length === 0) {
        assert.equal(row, undefined, `${c.code} has no valid purchase`);
        continue;
      }
      const inWindow = completed.filter((i) => Date.parse(i.purchased_at) >= CUTOFF - 365 * DAY);
      const last = Math.max(...completed.map((i) => Date.parse(i.purchased_at)));
      assert.equal(row.frequency, inWindow.length, `${c.code} frequency`);
      assert.equal(Number(row.monetary), inWindow.reduce((a, i) => a + i.total_amount, 0), `${c.code} monetary`);
      assert.equal(row.recency_days, Math.floor((CUTOFF - last) / DAY), `${c.code} recency`);
    }
  }
});

test('RFM: segment is reproducible from evidence; scores are in range', () => {
  for (const key of Object.keys(SELLERS)) {
    for (const r of rfm[key]) {
      const t = r.evidence.thresholds;
      const m = Number(r.monetary);
      const seg =
        r.recency_days > t.r_churned_days ? 'Churned'
        : r.recency_days > t.r_at_risk_days ? 'At Risk'
        : r.lifetime_orders <= t.new_max_orders ? 'New'
        : r.recency_days <= t.r_recent_days && r.frequency >= t.f_high && t.monetary_threshold !== null && m >= Number(t.monetary_threshold) ? 'VIP'
        : 'Opportunity';
      assert.equal(r.segment, seg, r.customer_code);
      assert.equal(r.evidence.segment.name, r.segment);
      assert.ok(r.evidence.segment.rule.length > 0);
      const p = Number(r.churn_probability);
      assert.ok(p >= 0 && p <= 1, `${r.customer_code} churn ${p}`);
      assert.ok(r.satisfaction_score >= 0 && r.satisfaction_score <= 100);
    }
  }
});
