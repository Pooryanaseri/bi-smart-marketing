// Migration 0078: a customer's profit after the cost of serving them (GR-06). Rolled-back transactions.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0d1', role: 'authenticated', seller_id: A };
const AS_OF = '2026-10-01';
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const setCosts = (ship, fee, cod, ret) => db.query(`INSERT INTO public.analytics_settings (ship_cost_per_order, payment_fee_pct, cod_fee_per_order, return_cost_per_order)
  VALUES ($1, $2, $3, $4) ON CONFLICT (seller_id) DO UPDATE SET ship_cost_per_order = $1, payment_fee_pct = $2, cod_fee_per_order = $3, return_cost_per_order = $4`,
  [ship, fee, cod, ret]);
const rfmOf = (c) => q1(`SELECT lifetime_orders, aov, ipi_days, clv, evidence -> 'values' AS v, (evidence -> 'thresholds' ->> 'clv_lifetime_years')::numeric AS years
  FROM public.customer_rfm($1) WHERE customer_id = $2`, [AS_OF, c]);

test('nothing entered: only the messages are a cost; the gross margin (a model input) is unchanged', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rows = (await db.query(`SELECT evidence -> 'values' AS v FROM public.customer_rfm($1)`, [AS_OF])).rows;
    assert.ok(rows.length > 0);
    for (const { v } of rows) {
      const c = v.cost_to_serve;
      assert.deepEqual(c.entered, { shipping: false, payment_fee: false, cod_fee: false, return_cost: false });
      assert.equal(c.shipping_paid, null);
      assert.equal(Number(c.payment_fees) + Number(c.return_costs), 0);
      assert.equal(Number(c.contribution), Math.round(Number(c.lifetime_net_profit) - Number(c.marketing_cost)));
      assert.equal(Number(v.avg_margin).toFixed(4), (Number(c.lifetime_net_profit) / Number(c.lifetime_revenue)).toFixed(4));
    }
    assert.ok(rows.some(({ v }) => Number(v.cost_to_serve.messages) > 0 && Number(v.cost_to_serve.marketing_cost) > 0), 'the seed has messaged customers');
  });
});

test('costs entered: each part matches the invoices and message logs; CLV is on the contribution margin', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // a repeat customer; one order paid online, one cash on delivery, one returned (set directly, as an import would)
    const c = (await q1(`SELECT customer_id AS id FROM public.customer_rfm($1) WHERE lifetime_orders >= 3 ORDER BY customer_code LIMIT 1`, [AS_OF])).id;
    const inv = (await db.query(`SELECT id FROM public.invoices WHERE customer_id = $1 AND status = 'completed' AND purchased_at < '2026-09-01' ORDER BY purchased_at`, [c])).rows;
    assert.ok(inv.length >= 3);
    await asRole(db, 'none', async () => {
      await db.query("UPDATE public.invoices SET payment_method = 'online' WHERE id = $1", [inv[0].id]);
      await db.query("UPDATE public.invoices SET payment_method = 'cod' WHERE id = $1", [inv[1].id]);
      await db.query("UPDATE public.invoices SET status = 'returned', payment_method = 'online' WHERE id = $1", [inv[2].id]);
    });
    await setCosts(50_000, 2, 15_000, 70_000);
    const r = await rfmOf(c);
    const x = r.v.cost_to_serve;
    const ref = await q1(`SELECT count(*) FILTER (WHERE v.status = 'completed') AS kept, count(*) FILTER (WHERE v.status = 'returned') AS returned,
        sum(v.net_profit) FILTER (WHERE v.status = 'completed') AS profit, sum(v.shipping_cost) FILTER (WHERE v.status = 'completed') AS ship,
        sum(v.total_amount - v.wallet_amount) FILTER (WHERE i.payment_method = 'online') AS online,
        count(*) FILTER (WHERE v.status = 'completed' AND i.payment_method = 'cod') AS cod
      FROM public.v_valid_invoices v JOIN public.invoices i ON i.id = v.id
      WHERE v.customer_id = $1 AND v.purchased_at < app.day_start($2) AND v.status IN ('completed', 'returned')`, [c, AS_OF]);
    const msgs = await q1(`SELECT count(*) AS n FROM public.campaign_logs WHERE customer_id = $1 AND status <> 'suppressed' AND queued_at < app.day_start($2)`, [c, AS_OF]);
    assert.deepEqual(x.entered, { shipping: true, payment_fee: true, cod_fee: true, return_cost: true });
    assert.equal(Number(x.shipping_paid), 50_000 * (Number(ref.kept) + Number(ref.returned)), 'every shipped order, returned ones too');
    assert.equal(Number(x.shipping_charged), Number(ref.ship));
    assert.equal(Number(x.payment_fees), Math.round(0.02 * Number(ref.online) + 15_000 * Number(ref.cod)), 'gateway fee on online payments (returns included) + COD fee');
    assert.equal(Number(x.return_costs), 70_000 * Number(ref.returned));
    assert.equal(Number(x.messages), Number(msgs.n));
    assert.equal(Number(x.lifetime_net_profit), Number(ref.profit));
    assert.equal(Number(x.contribution), Math.round(Number(ref.profit) + Number(ref.ship) - Number(x.shipping_paid) - Number(x.payment_fees) - Number(x.return_costs) - Number(x.marketing_cost)));
    const cm = Number(x.contribution) / Number(x.lifetime_revenue);
    assert.equal(Number(r.v.contribution_margin).toFixed(4), cm.toFixed(4));
    assert.equal(Number(r.clv), Math.round(Number(r.aov) * 365 / Number(r.ipi_days) * (Number(ref.profit) + Number(ref.ship) - Number(x.shipping_paid)
      - Number(x.payment_fees) - Number(x.return_costs) - Number(x.marketing_cost)) / Number(x.lifetime_revenue) * Number(r.years)));
    // bounds: no negative cost, no gateway fee above 20%; only the owner's own store row is written (RLS)
    await expectSqlError(db, 'UPDATE public.analytics_settings SET payment_fee_pct = 25', [], '23514');
    await expectSqlError(db, 'UPDATE public.analytics_settings SET ship_cost_per_order = -1', [], '23514');
  });
});

test('a repeat customer who loses money is left out of incentive campaigns only (GR-06), with the reason recorded', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await setCosts(100_000_000, null, null, null);   // every customer loses money
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    const mk = async (incentive) => (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days,
        incentive_type, incentive_discount_pct, expected_uplift_pct)
      VALUES ($1, 'winback', '{"segments":[]}', 'سلام، محصولات جدید پاییزی رسید.', 'sms', 20, 7, $2, $3, 5) RETURNING id`,
      [`هزینه ${incentive}`, incentive, incentive === 'discount' ? 10 : 0])).id;
    const withDisc = await mk('discount');
    const plain = await mk('none');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
    await asRole(db, 'app_worker', async () => {
      await db.query('SELECT app.submit_campaign_at($1, $2)', [withDisc, AS_OF]);
      await db.query('SELECT app.submit_campaign_at($1, $2)', [plain, AS_OF]);
    });
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const reasons = async (id) => (await db.query(`SELECT a.exclusion_reason AS reason, r.lifetime_orders AS n
      FROM public.campaign_assignments a JOIN public.customer_rfm($2) r ON r.customer_id = a.customer_id WHERE a.campaign_id = $1`, [id, AS_OF])).rows;
    const d = await reasons(withDisc);
    assert.ok(d.some((x) => x.reason === 'unprofitable_customer'));
    for (const x of d) {
      if (x.reason === 'unprofitable_customer') assert.ok(x.n >= 2, 'never a first-time buyer');
      if (x.n >= 2) assert.ok(x.reason !== null, 'every repeat customer is excluded (this reason or an earlier one)');
    }
    assert.ok(d.some((x) => x.n < 2 && x.reason === null), 'new customers still get the offer');
    assert.ok(!(await reasons(plain)).some((x) => x.reason === 'unprofitable_customer'), 'a plain message is not an incentive');
  });
});

test('a change of message costs makes the customer snapshot stale', async () => {
  await asClaims(db, JOB, async () => {
    await asRole(db, 'app_worker', () => db.query("SELECT public.refresh_analytics_snapshots($1, true)", [AS_OF]));
    await asRole(db, 'none', () => db.query("UPDATE public.customer_metrics_daily SET computed_at = now() + interval '1 hour' WHERE seller_id = $1 AND as_of = $2", [A, AS_OF]));
    const current = async () => (await asRole(db, 'none', () => q1('SELECT app.rfm_snapshot_current($1, $2) AS c', [A, AS_OF]))).c;
    assert.equal(await current(), true);
    await asRole(db, 'none', async () => {
      await db.query('SET LOCAL session_replication_role = replica');   // set the time directly, as a later transaction would
      await db.query("UPDATE public.messaging_settings SET cost_per_message_sms = 150, updated_at = now() + interval '2 hours' WHERE seller_id = $1", [A]);
      await db.query('SET LOCAL session_replication_role = origin');
    });
    assert.equal(await current(), false);
  });
});

test('0081: a repeat customer who loses money after the cost to serve gets no wallet credit or discount from the suggestions', async () => {
  const { asRole, clearSuggestions, ignorePriceSensitivity, unprovenMessageUplift } = await import('./helpers.mjs');
  await asClaims(db, JOB, async () => {
    const all = () => asRole(db, 'none', async () => (await db.query(
      "SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND status <> 'executed'", [A])).rows, 'app_worker');
    await asRole(db, 'none', () => clearSuggestions(db), 'app_worker');
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A), 'app_worker');
    await asRole(db, 'none', () => unprovenMessageUplift(db, A), 'app_worker');
    await db.query('SELECT public.generate_suggestions($1::date)', [AS_OF]);
    const wb = (await all()).find((s) => s.suggestion_type === 'winback');
    assert.ok(wb, 'the seed has a winback customer');
    await asRole(db, 'none', async () => {
      await clearSuggestions(db);
      for (let i = 0; i < 2; i++) {
        await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status,
          idempotency_key, expires_at, executed_at, result_type)
          VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'low', 'sms', 'empathetic', 'none', 'executed',
                  $3, now(), now() - interval '20 days', 'no_purchase')`, [A, wb.customer_id, `old:${i}`]);
      }
      await db.query(`INSERT INTO public.analytics_settings (seller_id, ship_cost_per_order) VALUES ($1, 100000000)
        ON CONFLICT (seller_id) DO UPDATE SET ship_cost_per_order = 100000000`, [A]);
    }, 'app_worker');
    await db.query('SELECT public.generate_suggestions($1::date)', [AS_OF]);
    const s = (await all()).find((x) => x.customer_id === wb.customer_id);
    assert.deepEqual([s.suggestion_type, s.reason_code, s.recommended_incentive], ['no_action', 'unprofitable_customer', 'none']);
    assert.equal(s.reason_metadata_json.next_best_action.unprofitable_customer, true);
  }, 'app_worker');
});
