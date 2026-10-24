// Migration 0112: data → analysis → insight → decision → value. The nightly cycle turns each analysis into insights,
// runs the safe ones, waits for the owner on the rest, undoes on request and measures what was done.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0d9', role: 'authenticated', seller_id: seller });
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const claims = (c) => db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(c)]);
const key = () => `t-${randomUUID()}`;
const TODAY = new Intl.DateTimeFormat('en-CA', { timeZone: 'Asia/Tehran' }).format(new Date());   // the books' date

/** one nightly run for store A as the worker, back to the owner after */
async function refresh(asOf = SEED_ANCHOR) {
  await claims(JOB(A));
  const r = await asRole(db, 'app_worker', async () => (await q1('SELECT public.refresh_insights($1::date) AS r', [asOf])).r);
  await claims(ownerOf(A));
  return r;
}
const insight = (action, extra = '') => q1(`SELECT * FROM public.insights WHERE action = $1 ${extra} ORDER BY created_at DESC LIMIT 1`, [action]);

test('the nightly run: only findings that pass their data gates; every held one counted with its reason; a second run adds nothing', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const r1 = await refresh();
    assert.deepEqual(r1.errors, [], 'every analysis ran');
    assert.equal(r1.stale_data, false, 'the seed sells up to the day before the anchor');
    // pricing: a rise reaches the owner only when it pays at the worst case of the 95% range (0113)
    const cands = (await db.query(`SELECT * FROM public.price_increase_suggestions($1::date)
      WHERE reason IN ('raise_pays', 'uncertain', 'below_cost') AND proposed_price IS NOT NULL AND proposed_price <> price`, [SEED_ANCHOR])).rows;
    const robust = cands.filter((c) => Number(c.weekly_units) >= 1 && (c.reason === 'below_cost'
      || (['product', 'category'].includes(c.source) && c.reason === 'raise_pays' && Number(c.worst_case_np_per_week) > 0)));
    const open = (await db.query("SELECT * FROM public.insights WHERE action = 'set_price' AND status = 'open'")).rows;
    assert.deepEqual(open.map((i) => i.subject_id).sort(), robust.map((c) => c.product_id).sort());
    for (const i of open) {
      assert.ok(i.analysis.gates, 'the gates are in the evidence');
      assert.ok(Number(i.expected_value) <= Number(i.data.expected_central_per_month ?? Infinity), 'the conservative value is shown');
    }
    const run = await q1("SELECT checked, raised, held FROM public.insight_runs WHERE feature = 'pricing' AND as_of = $1", [SEED_ANCHOR]);
    assert.equal(run.checked, cands.length);
    assert.equal(run.checked - run.raised, Object.values(run.held).reduce((a, b) => a + b, 0), 'every held candidate has its reason');
    if (cands.some((c) => c.reason === 'uncertain')) assert.ok(run.held.not_robust >= 1);
    const r2 = await refresh();
    assert.equal(r2.auto_executed, 0);
    assert.equal((await q1("SELECT count(*)::int n FROM public.insights WHERE status = 'open' AND automation = 'approval'")).n, r2.waiting_for_owner);
    assert.equal((await q1('SELECT public.pending_decisions_summary() AS s')).s.insights, r2.waiting_for_owner, 'in the owner digest');
    // only the worker runs the cycle; another store sees none of it
    await expectSqlError(db, 'SELECT public.refresh_insights($1::date)', [SEED_ANCHOR], '42501');
    await claims(ownerOf(B));
    assert.equal((await q1('SELECT count(*)::int n FROM public.insights WHERE seller_id = $1', [A])).n, 0);
    assert.equal((await q1('SELECT count(*)::int n FROM public.insight_runs WHERE seller_id = $1', [A])).n, 0);
  });
});

test('stale data: while no valid invoice came in for 14 days, sales-based findings wait and open ones expire', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await refresh();
    const r = await refresh('2026-12-31');
    assert.equal(r.stale_data, true);
    assert.equal(r.last_sale, '2026-09-30');
    for (const f of ['pricing', 'dead_stock', 'product_pnl']) {
      const run = await q1('SELECT checked, raised, held FROM public.insight_runs WHERE feature = $1 AND as_of = $2', [f, '2026-12-31']);
      assert.equal(run.raised, 0, f);
      if (run.checked) assert.equal(run.held.stale_data, run.checked, f);
    }
    assert.equal((await q1("SELECT count(*)::int n FROM public.insights WHERE status = 'open' AND feature IN ('pricing', 'dead_stock', 'product_pnl')")).n, 0);
  });
});

/** an open price finding as the cycle writes it (the decision mechanics, apart from the gates) */
async function priceFinding() {
  const pr = await q1('SELECT id, name, sale_price FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
  await asRole(db, 'none', () => db.query("UPDATE public.insights SET status = 'expired' WHERE seller_id = $1 AND action = 'set_price' AND subject_id = $2 AND status = 'open'", [A, pr.id]));
  return asRole(db, 'none', () => q1(`INSERT INTO public.insights (seller_id, feature, action, automation, subject_type, subject_id, subject_key, subject_name,
      finding, data, analysis, proposal, expected_value, value_basis, first_seen, last_seen, idempotency_key)
    VALUES ($1, 'pricing', 'set_price', 'approval', 'product', $2, $7, $3, 'raise_pays', $4, '{"rule":"test"}', $5, 1000, 'per_month',
            $6, $6, 'test:price') RETURNING *`,
    [A, pr.id, pr.name, { price: Number(pr.sale_price) }, { new_price: Number(pr.sale_price) + 5000 }, SEED_ANCHOR, pr.id]));
}

test('approve runs the action (audited); undo restores it; a reason for every no; staff never decide', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const p = await priceFinding();
    await claims(tenant(A));
    await expectSqlError(db, 'SELECT public.decide_insight($1, true)', [p.id], '42501');
    await claims(ownerOf(A));
    await expectSqlError(db, 'SELECT public.decide_insight($1, false)', [p.id], '22023');
    await db.query("SELECT public.decide_insight($1, true, 'آزمون قیمت')", [p.id]);
    const after1 = await q1('SELECT sale_price FROM public.products WHERE id = $1', [p.subject_id]);
    assert.equal(Number(after1.sale_price), Number(p.proposal.new_price));
    const done = await q1('SELECT status, execution, decided_by FROM public.insights WHERE id = $1', [p.id]);
    assert.equal(done.status, 'done');
    assert.equal(Number(done.execution.old_price), Number(p.data.price));
    assert.ok(done.decided_by);
    const audited = await asRole(db, 'none', async () => (await q1(`SELECT after ->> 'sale_price' v FROM public.audit_log
      WHERE seller_id = $1 AND entity = 'product' AND entity_id = $2 ORDER BY seq DESC LIMIT 1`, [A, p.subject_id])).v);
    assert.equal(Number(audited), Number(p.proposal.new_price), 'the change is in the audit log (and is measured from there)');
    // done: not raised again before it is measured (GR-11)
    await refresh();
    assert.equal((await q1("SELECT count(*)::int n FROM public.insights WHERE action = 'set_price' AND subject_key = $1 AND status = 'open'", [p.subject_key])).n, 0);
    await expectSqlError(db, 'SELECT public.undo_insight($1, NULL)', [p.id], '22023');
    await db.query("SELECT public.undo_insight($1, 'مشتری‌ها شکایت کردند')", [p.id]);
    assert.equal(Number((await q1('SELECT sale_price FROM public.products WHERE id = $1', [p.subject_id])).sale_price), Number(p.data.price));
    assert.equal((await q1('SELECT status FROM public.insights WHERE id = $1', [p.id])).status, 'undone');
  });
  await asClaims(db, ownerOf(A), async () => {
    // a price changed by hand after the analysis: the approval refuses and the finding is analysed again
    const q = await priceFinding();
    await asRole(db, 'none', () => db.query('UPDATE public.products SET sale_price = sale_price + 1000 WHERE id = $1', [q.subject_id]));
    await expectSqlError(db, "SELECT public.decide_insight($1, true, 'x')", [q.id], '22023');
  });
});

test('a kind of action that lost money is switched off by itself; once the owner turns it back on, never again', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', async () => {
      const cust = (await q1('SELECT id FROM public.customers WHERE seller_id = $1 ORDER BY id LIMIT 1', [A])).id;
      for (let i = 0; i < 3; i++) {
        const c = await q1(`INSERT INTO public.campaigns (seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days, status)
          VALUES ($1, $2, 'retention', '{"segments":[]}', 'سلام', 'sms', 20, 7, 'draft') RETURNING id`, [A, `ic-${i}`]);
        await db.query('SET LOCAL session_replication_role = replica');
        await db.query("UPDATE public.campaigns SET status = 'measured' WHERE id = $1", [c.id]);
        await db.query('SET LOCAL session_replication_role = origin');
        await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
            reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level, recommended_channel,
            recommended_tone, recommended_incentive, status, idempotency_key, expires_at, campaign_id)
          VALUES ($1, $2, 'customer', 'vip_care', 't', 'd', 'r', '{}', 1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'executed', $3, now() + interval '1 day', $4)`,
          [A, cust, `ic:${i}`, c.id]);
        await db.query(`INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
          VALUES ($1, $2, 'campaign', 'not_positive', now(), $3)`, [A, c.id,
          JSON.stringify({ delta_net_profit: -900000, delta_net_profit_95: [-2000000, -100000], message_cost: 1000, wallet_cost: 0, treatment: { customers: 40 } })]);
      }
    });
    await refresh();
    const k = await insight('pause_action_kind', "AND subject_key = 'vip_care'");
    assert.deepEqual([k.status, k.automation, k.decided_by], ['done', 'auto', null]);
    assert.ok(Number(k.expected_value) > 0, 'the loss it stops, per month');
    const sw = await q1("SELECT enabled, note FROM public.action_kind_switches WHERE kind = 'vip_care'");
    assert.equal(sw.enabled, false);
    assert.match(sw.note, /خودکار/);
    await db.query("SELECT public.undo_insight($1, 'این بار پیام را عوض کرده‌ام')", [k.id]);
    assert.equal((await q1("SELECT enabled FROM public.action_kind_switches WHERE kind = 'vip_care'")).enabled, true);
    await asRole(db, 'none', () => db.query("UPDATE public.insights SET decided_at = now() - interval '40 days' WHERE id = $1", [k.id]));
    await refresh();
    assert.equal((await q1("SELECT count(*)::int n FROM public.insights WHERE action = 'pause_action_kind' AND subject_key = 'vip_care' AND status <> 'undone'")).n, 0,
      'the owner\'s own "on" is respected');
  });
});

test('credit: a bounced cheque → cash only on approval; then staff cannot sell on account, the owner can; staff never see it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await db.query('SELECT public.acc_init()');
    const cash = (await q1("SELECT id FROM public.acc_accounts WHERE kind = 'cash' AND is_system LIMIT 1")).id;
    const pr = await q1('SELECT id FROM public.products WHERE is_active ORDER BY sku LIMIT 1');
    const c = (await q1(`SELECT id FROM public.customers c WHERE erased_at IS NULL
      AND NOT EXISTS (SELECT 1 FROM public.acc_lines l WHERE l.customer_id = c.id) ORDER BY code LIMIT 1`)).id;
    const sale = (paid) => db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), customer_id: c,
      items: [{ product_id: pr.id, quantity: 1, unit_price: 500000 }], payments: paid ? [{ account_id: cash, amount: paid }] : [] }]);
    await sale(0);
    const ch = (await q1('SELECT public.acc_cheque($1) AS id', [{ direction: 'received', idempotency_key: key(), cheque_number: '8101',
      amount: 500000, due_date: TODAY, customer_id: c }])).id;
    await db.query("SELECT public.acc_settle_cheque($1, 'bounce')", [ch]);
    await refresh(TODAY);
    const i = await insight('cash_only', 'AND subject_id = $2'.replace('$2', `'${c}'`));
    assert.deepEqual([i.finding, i.automation, i.status], ['bounced', 'approval', 'open']);
    await claims(tenant(A));
    assert.equal((await q1("SELECT count(*)::int n FROM public.insights WHERE feature = 'credit'")).n, 0, 'what customers owe is the owner\'s');
    await expectSqlError(db, 'UPDATE public.customers SET cash_only = true WHERE id = $1', [c], '42501');
    await claims(ownerOf(A));
    await db.query("SELECT public.decide_insight($1, true, 'چک برگشتی')", [i.id]);
    assert.equal((await q1('SELECT cash_only FROM public.customers WHERE id = $1', [c])).cash_only, true);
    await claims(tenant(A));
    await expectSqlError(db, 'SELECT public.acc_sale($1)', [{ idempotency_key: key(), customer_id: c,
      items: [{ product_id: pr.id, quantity: 1, unit_price: 100000 }], payments: [] }], '22023');
    await db.query('SELECT public.acc_sale($1)', [{ idempotency_key: key(), customer_id: c,
      items: [{ product_id: pr.id, quantity: 1, unit_price: 100000 }], payments: [{ account_id: cash, amount: 100000 }] }]);
    await claims(ownerOf(A));
    await sale(0);
    await db.query('SELECT public.set_cash_only($1, false)', [c]);
    assert.equal((await q1('SELECT cash_only FROM public.customers WHERE id = $1', [c])).cash_only, false);
  });
});

test('a loss-making product stops being reordered on approval; a finding gone expires; measurement says what it can', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // the cheapest seeded product sold at a loss: its recorded profit made negative
    const p = await q1(`SELECT p.id FROM public.products p WHERE p.is_active AND EXISTS (SELECT 1 FROM public.buy_plan($1::date) b WHERE b.product_id = p.id)
      ORDER BY p.sku LIMIT 1`, [SEED_ANCHOR]);
    if (p) {
      await asRole(db, 'none', async () => {
        await db.query('SET LOCAL session_replication_role = replica');
        await db.query(`UPDATE public.invoice_items SET net_profit = -100000 WHERE product_id = $1`, [p.id]);
        await db.query('SET LOCAL session_replication_role = origin');
      });
      await refresh();
      const i = await insight('pause_reorder', `AND subject_id = '${p.id}'`);
      assert.equal(i.finding, 'loss');
      await db.query("SELECT public.decide_insight($1, true, 'زیان‌ده')", [i.id]);
      assert.equal((await q1('SELECT count(*)::int n FROM public.buy_plan($1::date) WHERE product_id = $2', [SEED_ANCHOR, p.id])).n, 0, 'left out of the buy plan');
    }
    // an open finding that is not found again expires
    const stale = await asRole(db, 'none', async () => q1(`INSERT INTO public.insights (seller_id, feature, action, automation, subject_type, subject_key, finding,
        data, analysis, first_seen, last_seen, idempotency_key)
      VALUES ($1, 'pricing', 'set_price', 'approval', 'product', 'gone', 'raise_pays', '{}', '{}', '2026-09-01', '2026-09-01', 'test:gone') RETURNING id`, [A]));
    // done long ago: measured (or said why not)
    const old = await asRole(db, 'none', async () => q1(`INSERT INTO public.insights (seller_id, feature, action, automation, subject_type, subject_key, finding,
        data, analysis, first_seen, last_seen, status, executed_at, execution, idempotency_key)
      VALUES ($1, 'buy_plan', 'buy_list', 'auto', 'store', 'week:old', 'need', '{}', '{}', '2026-08-01', '2026-08-01', 'done', '2026-08-01', '{}', 'test:old') RETURNING id`, [A]));
    await refresh();
    assert.equal((await q1('SELECT status FROM public.insights WHERE id = $1', [stale.id])).status, 'expired');
    const m = await q1('SELECT measured_at, measured_value, measurement FROM public.insights WHERE id = $1', [old.id]);
    assert.ok(m.measured_at);
    assert.equal(m.measured_value, null, 'no number is made up');
    assert.equal(m.measurement.method, 'not measurable');
    // the page's summary per feature
    const cyc = (await db.query('SELECT * FROM public.insight_cycle(3650)')).rows;
    assert.ok(cyc.some((x) => x.feature === 'pricing' && x.expired >= 1));
  });
  for (const fn of ['public.refresh_insights(date)']) {
    assert.equal((await q1("SELECT has_function_privilege('authenticated', $1, 'EXECUTE') AS x", [fn])).x, false, fn);
  }
});

test('a loss on a handful of sales is not a finding: held as too few sales (0113)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const p = await asRole(db, 'none', async () => {
      const pr = await q1(`INSERT INTO public.products (seller_id, sku, name, cost_price, sale_price, is_active)
        VALUES ($1, 'GATE-1', 'کالای آزمون دروازه', 90000, 100000, true) RETURNING id`, [A]);
      await db.query(`INSERT INTO public.inventory_events (seller_id, product_id, event_type, quantity, occurred_at)
        VALUES ($1, $2, 'receipt', 5, '2026-09-01T08:00:00Z')`, [A, pr.id]);
      for (const [i, status] of ['completed', 'returned', 'returned'].entries()) {
        const inv = await q1(`INSERT INTO public.invoices (seller_id, order_number, status, subtotal, total_amount, purchased_at)
          VALUES ($1, $2, $3, 100000, 100000, '2026-09-20T08:00:00Z') RETURNING id`, [A, `GATE-${i}`, status]);
        await db.query(`INSERT INTO public.invoice_items (seller_id, invoice_id, product_id, quantity, unit_price, cost_price, net_profit)
          VALUES ($1, $2, $3, 1, 100000, 90000, 10000)`, [A, inv.id, pr.id]);
      }
      await db.query(`INSERT INTO public.analytics_settings (seller_id, return_cost_per_order) VALUES ($1, 200000)
        ON CONFLICT (seller_id) DO UPDATE SET return_cost_per_order = 200000`, [A]);
      return pr;
    });
    const pnl = await q1("SELECT units, verdict FROM public.product_pnl($1::date, 90) WHERE sku = 'GATE-1'", [SEED_ANCHOR]);
    assert.deepEqual([pnl.units, pnl.verdict], [1, 'loss'], 'the analysis itself says loss');
    await refresh();
    assert.equal((await q1("SELECT count(*)::int n FROM public.insights WHERE action = 'pause_reorder' AND subject_id = $1", [p.id])).n, 0,
      'one sale and two returns are not enough to stop buying a product');
    const run = await q1("SELECT held FROM public.insight_runs WHERE feature = 'product_pnl' AND as_of = $1", [SEED_ANCHOR]);
    assert.ok(run.held.too_few_sales >= 1);
  });
});
