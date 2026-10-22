// Migration 0080: how deep a discount pays per product, and a staged markdown for dead stock (GR-06). Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const AS_OF = '2026-10-01';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

/** A new category with one product that sells 2 a week at full price and 10 a week at 20% off (20 complete weeks). */
async function responsiveProduct() {
  const cat = (await q1("INSERT INTO public.product_categories (name) VALUES ($1) RETURNING id", [`آزمون ${randomUUID().slice(0, 6)}`])).id;
  const sku = `DD-${randomUUID().slice(0, 6).toUpperCase()}`;
  const p = (await q1(`INSERT INTO public.products (category_id, sku, name, cost_price, sale_price) VALUES ($1, $2, 'کالای آزمون', 100000, 200000) RETURNING id`, [cat, sku])).id;
  for (let k = 1; k <= 20; k++) {
    const disc = k % 2 === 0;
    const units = disc ? 10 : 2;
    const gross = units * 200000;
    const d = disc ? gross * 0.2 : 0;
    const at = new Date(Date.parse(`${AS_OF}T08:00:00Z`) - (7 * k + 3) * 864e5).toISOString();
    const inv = (await q1(`INSERT INTO public.invoices (order_number, status, subtotal, discount_amount, total_amount, net_profit, purchased_at)
      VALUES ($1, 'completed', $2::numeric, $3::numeric, $2::numeric - $3::numeric, $2::numeric - $3::numeric - $4::numeric, $5) RETURNING id`, [`${sku}-${k}`, gross, d, units * 100000, at])).id;
    await db.query(`INSERT INTO public.invoice_items (invoice_id, product_id, quantity, unit_price, discount_amount, cost_price, net_profit)
      VALUES ($1, $2, $3, 200000, $4, 100000, $5)`, [inv, p, units, d, gross - d - units * 100000]);
  }
  return { cat, p, sku };
}

test('a product that sells more at a discount: the depth with the largest positive Δ weekly net profit, from the conservative slope', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { p } = await responsiveProduct();
    const r = await q1('SELECT * FROM public.product_discount_response($1) WHERE product_id = $2', [AS_OF, p]);
    assert.equal(r.source, 'product');
    assert.deepEqual([r.weeks, r.discounted_weeks], [20, 10]);
    // ln(1+u) is ln 3 at 0% and ln 11 at 20%, exactly: slope (ln 11 - ln 3) / 20, no residual, so the bounds equal it
    const b = (Math.log(11) - Math.log(3)) / 20;
    assert.ok(Math.abs(Number(r.slope) - b) < 1e-5 && Math.abs(Number(r.slope_lo) - b) < 1e-5);
    assert.equal(Number(r.base_weekly_units), 2);
    const maxd = Number((await q1('SELECT coalesce(max_discount_pct, 30) AS m FROM public.messaging_settings')).m);
    const dnp = (d) => (3 * Math.exp(b * d) - 1) * (200000 * (1 - d / 100) - 100000) - 2 * 100000;
    let best = 0;
    for (let d = 5; d <= maxd; d += 5) if (200000 * (1 - d / 100) >= 100000 && dnp(d) > 0 && (best === 0 || dnp(d) > dnp(best))) best = d;
    assert.ok(best > 0);
    assert.equal(Number(r.recommended_depth_pct), best);
    assert.equal(Number(r.delta_np_per_week), Math.round(dnp(best)));
    assert.equal(r.verdict, 'discount_pays');
    assert.equal(r.evidence.depths.length, Math.floor(maxd / 5), 'every depth with its numbers (GR-09)');
  });
});

test('no evidence that a discount sells more (the seeded products): no discount is recommended; never below cost', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rows = (await db.query("SELECT * FROM public.product_discount_response($1) WHERE sku LIKE 'NG-%'", [AS_OF])).rows;
    assert.ok(rows.length > 0);
    for (const r of rows) {
      if (Number(r.slope_lo) <= 0) {
        assert.equal(Number(r.recommended_depth_pct), 0, r.sku);
        assert.equal(r.verdict, 'no_profitable_discount');
      }
      for (const d of r.evidence.depths) assert.ok(Number(r.price) * (1 - d.depth_pct / 100) >= Number(r.cost), `${r.sku} ${d.depth_pct}% below cost`);
    }
  });
});

test('dead stock: two-week stages at rising depths, each adding net profit (margin + holding cost saved); none without a known response', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const { cat } = await responsiveProduct();
    // a product of that category bought 200 days ago and never sold: dead stock
    const dead = (await q1(`INSERT INTO public.products (category_id, sku, name, cost_price, sale_price) VALUES ($1, $2, 'کالای راکد آزمون', 100000, 200000) RETURNING id`,
      [cat, `DD-DEAD-${randomUUID().slice(0, 4).toUpperCase()}`])).id;
    await db.query(`INSERT INTO public.inventory_events (product_id, event_type, quantity, occurred_at) VALUES ($1, 'receipt', 40, $2::timestamptz - interval '200 days')`, [dead, `${AS_OF}T08:00:00Z`]);
    await db.query('INSERT INTO public.analytics_settings (holding_cost_pct_month) VALUES (2) ON CONFLICT (seller_id) DO UPDATE SET holding_cost_pct_month = 2');
    const plan = await q1('SELECT * FROM public.markdown_plan($1) WHERE product_id = $2', [AS_OF, dead]);
    assert.ok(plan, 'the never-sold product is dead stock');
    assert.equal(plan.source, 'category', 'no sales of its own: the category response');
    assert.equal(plan.verdict, 'plan');
    const b = Number(plan.slope_lo);
    const hold = 100000 * 0.02 / 30.4375;
    let left = 40;
    plan.stages.forEach((s, i) => {
      const q = Math.min(left, 2 * (Math.exp(b * s.depth_pct) - 1));
      const gain = q * (200000 * (1 - s.depth_pct / 100) - 100000) + q * hold * 7 * (12 - 2 * i - 1);
      assert.equal(s.stage, i + 1);
      assert.ok(Math.abs(Number(s.expected_units) - q) < 0.06, `stage ${i + 1} units`);
      assert.ok(Math.abs(Number(s.delta_net_profit) - gain) < 1, `stage ${i + 1} Δ net profit`);
      assert.ok(Number(s.delta_net_profit) > 0 && 200000 * (1 - s.depth_pct / 100) >= 100000);
      if (i > 0) assert.ok(s.depth_pct > plan.stages[i - 1].depth_pct, 'rising depths');
      left -= q;
    });
    assert.equal(plan.evidence.holding_cost_pct_month, 2);
    // the seeded dead stock has no evidence of a response: no plan
    for (const r of (await db.query("SELECT * FROM public.markdown_plan($1) WHERE sku LIKE 'NG-%'", [AS_OF])).rows) {
      assert.equal(r.stages.length, 0, r.sku);
      assert.notEqual(r.verdict, 'plan');
    }
    // bounds of the setting; the dead-stock suggestion carries the plan as evidence
    await expectSqlError(db, 'UPDATE public.analytics_settings SET holding_cost_pct_month = 25', [], '23514');
  });
});

test('the dead-stock suggestion carries its markdown plan as evidence (still waiting for the owner, GR-07)', async () => {
  const { asRole, clearSuggestions } = await import('./helpers.mjs');
  const JOB = { sub: '00000000-0000-0000-0000-00000000a0d2', role: 'authenticated', seller_id: A };
  await asClaims(db, JOB, async () => {
    await asRole(db, 'none', () => clearSuggestions(db), 'app_worker');
    await db.query('SELECT public.generate_suggestions($1::date)', [AS_OF]);
    const rows = await asRole(db, 'none', async () => (await db.query(
      "SELECT status, reason_metadata_json AS m, expected_net_profit FROM public.smart_suggestions WHERE seller_id = $1 AND suggestion_type = 'dead_stock_clearance'", [A])).rows, 'app_worker');
    assert.ok(rows.length > 0);
    for (const r of rows) {
      assert.equal(r.status, 'pending_approval');
      assert.ok(r.m.markdown_plan && ['plan', 'no_profitable_markdown', 'unknown_response'].includes(r.m.markdown_plan.verdict), JSON.stringify(r.m));
      assert.equal(Number(r.expected_net_profit), 0, 'an alert claims no profit');
    }
  }, 'app_worker');
});
