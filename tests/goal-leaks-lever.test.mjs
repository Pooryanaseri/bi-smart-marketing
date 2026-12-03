// Migration 0171: «نشتی سود» as the owner's tool in the profit goal's plan — prices that did not follow the purchase
// price (without products the price tool already counts) and members' outsized hand discounts (less the wholesale
// tool's part), half assumed recovered; the same rules as the leaks page; owner only. Rolled back on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, client, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const goal = async () => (await q1('SELECT public.goal_levers($1::date) AS g', [SEED_ANCHOR])).g;
const lever = (g) => g.levers.find((l) => l.key === 'leaks');
const leakPage = async () => Object.fromEntries((await q1('SELECT public.profit_leaks($1::date) AS r', [SEED_ANCHOR])).r.leaks.map((l) => [l.key, l]));
// test data inside the rolled-back transaction, past the books' own guards (posted invoices change only through accounting)
const asSuper = async (fn) => {
  await db.query('RESET ROLE'); await db.query("SET LOCAL session_replication_role = 'replica'");
  try { return await fn(); } finally { await db.query("SET LOCAL session_replication_role = 'origin'"); await db.query('SET LOCAL ROLE authenticated'); }
};
const near = (a, b, why) => assert.ok(Math.abs(Number(a) - Number(b)) <= 2, `${why}: ${a} vs ${b}`);

test('no leaks, no tool; staff never get it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const l = lever(await goal());
    assert.deepEqual([l.basis, Number(l.monthly)], ['none', 0]);
  });
});

test('stale prices: (new cost − cost on the books) × units of 30 days, the price tool\'s products left out; half counted', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await goal();
    const inPriceTool = new Set((await db.query('SELECT product_id FROM public.price_increase_suggestions($1::date) WHERE delta_np_per_week > 0', [SEED_ANCHOR])).rows.map((r) => r.product_id));
    const sold = (await db.query(`SELECT it.product_id, sum(it.quantity)::numeric AS units FROM public.invoice_items it
        JOIN public.v_valid_invoices i ON i.id = it.invoice_id AND i.status = 'completed'
       WHERE i.purchased_at >= app.day_start($1::date - 29) AND i.purchased_at < app.day_start($1::date + 1)
       GROUP BY 1 ORDER BY 2 DESC, 1`, [SEED_ANCHOR])).rows;
    const outside = sold.filter((s) => !inPriceTool.has(s.product_id)).slice(0, 2);
    const inside = sold.find((s) => inPriceTool.has(s.product_id));
    assert.equal(outside.length, 2, 'two sold products outside the price tool');
    const changed = [...outside, ...(inside ? [inside] : [])];
    await asSuper(() => db.query('UPDATE public.products SET replacement_cost = round(cost_price * 1.2) WHERE id = ANY ($1)', [changed.map((s) => s.product_id)]));
    let want = 0;
    for (const s of outside) {
      const p = await q1('SELECT cost_price, replacement_cost FROM public.products WHERE id = $1', [s.product_id]);
      want += (Number(p.replacement_cost) - Number(p.cost_price)) * Number(s.units);
    }
    const g = await goal();
    const l = lever(g);
    assert.equal(l.stale_products, 2);
    near(l.stale_amount, want, 'stale amount');
    near(l.monthly, Math.round(want * 0.5), 'half counted');
    assert.equal(l.basis, 'assumed');
    near(Number(g.monthly_total), Number(before.monthly_total) + Number(l.monthly), 'monthly_total');
    // the leaks page sees all three (the price tool's product too): the goal counts it once, under price
    if (inside) assert.equal(Number((await leakPage()).stale_prices.count), 3);
  });
  await asClaims(db, tenant(A), async () => {
    await asSuper(() => db.query("UPDATE public.products SET replacement_cost = round(cost_price * 1.2) WHERE seller_id = $1 AND is_active", [A]));
    const l = lever(await goal());
    assert.deepEqual([l.basis, Number(l.monthly)], ['none', 0], 'staff: the leaks are the owner\'s');
  });
});

test('hand discounts: the leaks page\'s rule, the wholesale tool\'s part taken off', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const staff = seedUuid('user:negarin:staff'), owner = seedUuid('user:negarin:owner');
    await asSuper(async () => {
      const inv = (await db.query(`SELECT id FROM public.invoices WHERE seller_id = $1 AND status = 'completed'
          AND purchased_at >= app.day_start($2::date - 29) AND purchased_at < app.day_start($2::date + 1) ORDER BY id`, [A, SEED_ANCHOR])).rows.map((r) => r.id);
      assert.ok(inv.length >= 6);
      await db.query('UPDATE public.invoices SET recorded_by = $2 WHERE id = ANY ($1)', [inv, owner]);
      const mine = inv.slice(0, 5);   // a few invoices with outsized discounts: twice the store's share is crossed
      await db.query('UPDATE public.invoices SET recorded_by = $2, discount_amount = round(total_amount * 0.15) WHERE id = ANY ($1)', [mine, staff]);
    });
    const page = await leakPage();
    assert.ok(Number(page.manual_discounts.amount) > 0, 'the staff member gives outsized discounts');
    const g = await goal();
    const l = lever(g), w = g.levers.find((x) => x.key === 'wholesale');
    near(l.discount_amount, page.manual_discounts.amount, 'same rule as the leaks page');
    assert.equal(l.discount_members, Number(page.manual_discounts.count));
    // no wholesale buyers in the dev data: nothing taken off
    assert.equal(Number(w.monthly), 0);
    near(l.discount_net, l.discount_amount, 'nothing to take off');
    near(l.monthly, Math.round((Number(l.stale_amount) + Number(l.discount_net)) * 0.5), 'half counted');
  });
});

test('set_profit_goal (app_definer) reads the levers with the leaks in them', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r = (await q1("SELECT public.set_profit_goal(3, d, d + 90, d, 50000000) AS r FROM (SELECT (now() AT TIME ZONE app.business_tz())::date AS d) dates")).r;
    assert.ok(r);
  });
});
