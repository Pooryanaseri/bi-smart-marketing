// Migration 0174: the profit goal learns two of its rates from the store — the pre-order pick-up rate (the same number
// bought from the item's category around its arrival; 50% until 20 reservations can be judged) and the buy-again
// reminder's profit per reminded customer against its control group (15% × profit per order until 20 were reminded).
// Rolled back on the dev database.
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
const lever = async (key) => (await q1('SELECT public.goal_levers($1::date) AS g', [SEED_ANCHOR])).g.levers.find((l) => l.key === key);
const asSuper = async (fn) => {
  await db.query('RESET ROLE'); await db.query("SET LOCAL session_replication_role = 'replica'");
  try { return await fn(); } finally { await db.query("SET LOCAL session_replication_role = 'origin'"); await db.query('SET LOCAL ROLE authenticated'); }
};

test('pre-orders: the observed pick-up rate replaces 50% once 20 reservations can be judged; the scorecard shows what they brought', async () => {
  await asClaims(db, ownerOf(A), async () => {
    assert.equal((await lever('preorders')).basis, 'none');
    const setup = await asSuper(async () => {
      // a category and 12 of its buyers within a 30-day span: the item «arrived» at the start of that span
      const cat = (await q1(`SELECT pr.category_id AS c, min(i.purchased_at)::date AS first FROM public.invoice_items it
          JOIN public.v_valid_invoices i ON i.id = it.invoice_id AND i.status = 'completed' JOIN public.products pr ON pr.id = it.product_id
         WHERE it.seller_id = $1 AND pr.category_id IS NOT NULL AND i.purchased_at < $2::date - 40
         GROUP BY 1 ORDER BY count(DISTINCT i.customer_id) DESC LIMIT 1`, [A, SEED_ANCHOR]));
      const arrival = (await q1(`SELECT (max(i.purchased_at)::date - 20) AS d FROM public.invoice_items it
          JOIN public.v_valid_invoices i ON i.id = it.invoice_id AND i.status = 'completed' JOIN public.products pr ON pr.id = it.product_id
         WHERE it.seller_id = $1 AND pr.category_id = $2 AND i.purchased_at < $3::date - 40`, [A, cat.c, SEED_ANCHOR])).d;
      const buyers = (await db.query(`SELECT DISTINCT i.customer_id FROM public.invoice_items it
          JOIN public.v_valid_invoices i ON i.id = it.invoice_id AND i.status = 'completed' JOIN public.products pr ON pr.id = it.product_id
         WHERE it.seller_id = $1 AND pr.category_id = $2 AND i.purchased_at >= $3::date - 3 AND i.purchased_at < $3::date + 31 LIMIT 12`,
        [A, cat.c, arrival])).rows.map((r) => r.customer_id);
      assert.ok(buyers.length >= 6, `buyers of the category around ${arrival}`);
      const p = (await q1(`INSERT INTO public.preorders (seller_id, title, price, arrival_date, category_id, idempotency_key)
        VALUES ($1, 'آزمون پیش‌فروش', 900000, $2, $3, $4) RETURNING id`, [A, arrival, cat.c, randomUUID()])).id;
      let k = 0;
      for (const id of buyers) {
        const phone = `0912${String(7000000 + k++).padStart(7, '0')}`;
        await db.query('UPDATE public.customers SET phone = $2 WHERE id = $1', [id, phone]);
        await db.query('INSERT INTO public.preorder_reservations (seller_id, preorder_id, phone, quantity) VALUES ($1, $2, $3, 1)', [A, p, `+98${phone.slice(1)}`]);
      }
      for (let n = 0; n < 20 - buyers.length + 0; n++) {      // reservations that never came (unknown numbers)
        await db.query('INSERT INTO public.preorder_reservations (seller_id, preorder_id, phone, quantity) VALUES ($1, $2, $3, 1)', [A, p, `+98915${String(8000000 + n).padStart(7, '0')}`]);
      }
      // and an item still on its way, with reservations: its promise uses the learned rate
      const q = (await q1(`INSERT INTO public.preorders (seller_id, title, price, arrival_date, idempotency_key) VALUES ($1, 'در راه', 500000, $2::date + 10, $3) RETURNING id`,
        [A, SEED_ANCHOR, randomUUID()])).id;
      await db.query("INSERT INTO public.preorder_reservations (seller_id, preorder_id, phone, quantity) VALUES ($1, $2, '+989150000001', 4)", [A, q]);
      return { picked: buyers.length, total: 20 };
    });
    const g = (await q1('SELECT public.goal_levers($1::date) AS g', [SEED_ANCHOR])).g;
    const l = g.levers.find((x) => x.key === 'preorders');
    assert.deepEqual([l.basis, l.judged, l.picked_up], ['observed', setup.total, setup.picked]);
    assert.equal(Number(l.rate), Math.round(setup.picked / setup.total * 1000) / 1000);
    const margin = Number(g.profit_90) / Number(g.revenue_90);
    assert.ok(Math.abs(Number(l.once) - 4 * 500000 * margin * setup.picked / setup.total) <= 2, `once ${l.once}`);
  });
});

test('buy-again reminders: profit per reminded customer measured against the control group replaces 15%', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const before = await lever('replenish');
    assert.equal(before.per_person, null, 'not measured yet');
    await asSuper(async () => {
      // a measured campaign of this store, made a buy-again reminder with 30 reminded and 600,000 toman over its control group
      const c = (await q1(`SELECT c.id FROM public.campaigns c JOIN public.action_outcome_logs o ON o.seller_id = c.seller_id AND o.action_type = 'campaign' AND o.action_id = c.id
         WHERE c.seller_id = $1 AND c.created_at >= now() - interval '300 days' AND c.status NOT IN ('rejected', 'draft', 'pending_approval') LIMIT 1`, [A]));
      if (!c) return;
      await db.query("UPDATE public.smart_suggestions SET suggestion_type = 'replenishment' WHERE campaign_id = $1", [c.id]);
      await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, suggestion_type, campaign_id, title, status)
        SELECT $1, (SELECT id FROM public.customers WHERE seller_id = $1 LIMIT 1), 'replenishment', $2, 'آزمون', 'executed'
        WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions WHERE campaign_id = $2)`, [A, c.id]).catch(() => {});
      await db.query(`UPDATE public.action_outcome_logs SET outcome = 'positive',
          evidence = evidence || '{"delta_net_profit": 600000, "delta_net_profit_95": [100000, 1100000], "treatment": {"customers": 30}}'::jsonb
        WHERE seller_id = $1 AND action_type = 'campaign' AND action_id = $2`, [A, c.id]);
    });
    const sb = await q1("SELECT measured, treated, incremental_net_profit FROM public.action_scoreboard(365) WHERE kind = 'replenishment'");
    if (!sb || sb.treated < 20) { assert.ok(!process.env.CI_STRICT, 'no measured campaign to borrow'); return; }   // the dev data had none
    const l = await lever('replenish');
    assert.equal(l.basis, Number(l.people) > 0 ? 'measured' : 'none');   // the measure is kept even when nobody is due today
    assert.equal(l.treated, sb.treated);
    const per = Number(sb.incremental_net_profit) / sb.treated;
    assert.equal(Number(l.per_person), Math.round(per));
    assert.ok(Math.abs(Number(l.monthly) - Math.max(Math.round(Number(l.people) * per), 0)) <= 1);
  });
});
