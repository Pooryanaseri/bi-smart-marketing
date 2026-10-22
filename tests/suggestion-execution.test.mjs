// Migration 0021: audience rules (PDF §13), templates (§10), executing suggestions
// through the campaign gates (§14) and the 7-day outcome loop (§15). Rolled back.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, unprovenMessageUplift } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0b4', role: 'authenticated', seller_id: A };
const DISPATCH_AT = `${SEED_ANCHOR}T07:00:00Z`;                 // 10:30 Tehran, outside quiet hours
const LATER = '2026-10-09';                                     // after the 7-day window
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asWorker = (fn) => asRole(db, 'app_worker', fn, 'app_worker');
const asOwnerDb = (fn) => asRole(db, 'none', fn, 'app_worker');
const call = (sql, params) => asWorker(async () => (await q1(sql, params)).r);

/** Clean slate inside the transaction, messaging switched on for the seller. */
async function prepare() {
  await asOwnerDb(async () => {
    await clearSuggestions(db);
    await db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]);
  });
  await asRole(db, 'none', () => unprovenMessageUplift(db, A), 'app_worker');
  // messages queued before the test (CI's job steps run the suggestions on the anchor day first) would exclude their
  // treated customers as recently messaged; how many depends on that run's random control draw, and a draw that left
  // fewer than two winback customers failed the outcome test (~5% of CI runs). Start from no recent messages.
  await asRole(db, 'none', () => db.query("DELETE FROM public.campaign_logs WHERE seller_id = $1 AND queued_at > $2::timestamptz - interval '60 days'",
    [A, DISPATCH_AT]));
  await call('SELECT public.generate_suggestions($1::date) AS r', [SEED_ANCHOR]);
}
// only the campaigns made from this test's suggestions (the nightly job may have made others earlier)
const suggestionCampaigns = () => asOwnerDb(async () => (await db.query(
  `SELECT * FROM public.campaigns WHERE seller_id = $1
      AND id IN (SELECT campaign_id FROM public.smart_suggestions WHERE campaign_id IS NOT NULL) ORDER BY name`, [A])).rows);

test('every template passes the fake-urgency validator and fills in the store / product', async () => {
  const types = [['winback', 0], ['winback', 1], ['reactivation', 0], ['reactivation', 1], ['vip_care', 0], ['welcome', 0], ['cross_sell', 0]];
  for (const [t, step] of types) {
    const r = await q1("SELECT app.suggestion_message($1, $2, 'پوشاک نگارین', 'شال پشمی') AS m", [t, step]);
    assert.ok(r.m && r.m.includes('پوشاک نگارین'), `${t}/${step}`);
    assert.equal((await q1('SELECT public.validate_campaign_message($1, false) AS v', [r.m])).v, null, `${t}/${step}: ${r.m}`);
  }
  assert.ok((await q1("SELECT app.suggestion_message('cross_sell', 0, 'x', 'شال پشمی') AS m")).m.includes('شال پشمی'));
  // no template for steps that need an incentive the platform cannot deliver yet
  assert.equal((await q1("SELECT app.suggestion_message('winback', 2, 'x') AS m")).m, null);
});

test('audience rules: explicit customers, recency, orders, city, exclusions, recent-message protection', async () => {
  await asClaims(db, JOB, async () => {
    const rfm = await asOwnerDb(async () => (await db.query(
      `SELECT r.customer_id, r.recency_days, r.lifetime_orders, cu.city FROM public.customer_rfm($1::date) r
         JOIN public.customers cu ON cu.id = r.customer_id WHERE r.seller_id = $2`, [SEED_ANCHOR, A])).rows);
    const audience = async (inclusion, exclusion = {}) => {
      const id = await asOwnerDb(async () => (await q1(
        `INSERT INTO public.campaigns (seller_id, name, objective, audience, inclusion_rules, exclusion_rules, message, channel)
         VALUES ($1, 'قواعد مخاطب', 'winback', '{"segments":[]}', $2, $3, 'سلام، کمکی از ما برمی‌آید؟', 'sms') RETURNING id`,
        [A, inclusion, exclusion])).id);
      await call('SELECT app.submit_campaign_at($1, $2::date) AS r', [id, SEED_ANCHOR]);
      return asOwnerDb(async () => (await db.query('SELECT customer_id, group_name, exclusion_reason FROM public.campaign_assignments WHERE campaign_id = $1', [id])).rows);
    };
    const pick = rfm.slice(0, 4).map((r) => r.customer_id);
    assert.deepEqual((await audience({ customer_ids: pick })).map((a) => a.customer_id).sort(), [...pick].sort());
    const old = await audience({ min_recency_days: 120, min_orders: 3 });
    assert.deepEqual(old.map((a) => a.customer_id).sort(),
      rfm.filter((r) => r.recency_days >= 120 && r.lifetime_orders >= 3).map((r) => r.customer_id).sort());
    const city = rfm[0].city;
    assert.ok((await audience({ cities: [city] })).every((a) => rfm.find((r) => r.customer_id === a.customer_id).city === city));
    const ex = await audience({ customer_ids: pick }, { customer_ids: [pick[0]] });
    assert.ok(!ex.some((a) => a.customer_id === pick[0]));
    // customers messaged in the last 7 days by another campaign are excluded with a visible reason
    const messaged = await asOwnerDb(async () => (await q1(
      `SELECT customer_id FROM public.campaign_logs WHERE seller_id = $1 AND status NOT IN ('suppressed', 'failed')
        AND queued_at > app.day_start($2::date) - interval '7 days' LIMIT 1`, [A, SEED_ANCHOR]))?.customer_id);
    if (messaged) {
      const r = await audience({ customer_ids: [messaged] }, { recently_messaged_days: 7 });
      assert.deepEqual(r.map((a) => [a.group_name, a.exclusion_reason]), [['excluded', 'recently_messaged']]);
    }
  }, 'app_worker');
});

test('approved suggestions run as campaigns with a control group; incentives wait; each suggestion runs once', async () => {
  await asClaims(db, JOB, async () => {
    await prepare();
    const r = await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    assert.ok(r.campaigns_created > 0 && r.campaigns_dispatched === r.campaigns_created);
    for (const c of await suggestionCampaigns()) {
      assert.equal(c.status, 'running');
      assert.deepEqual([c.control_group_pct, c.attribution_window_days, c.incentive_type, c.channel], [20, 7, 'none', 'sms']);
      assert.equal((await asOwnerDb(() => q1('SELECT public.validate_campaign_message($1, false) AS v', [c.message]))).v, null);
    }
    const rows = await asOwnerDb(async () => (await db.query('SELECT * FROM public.smart_suggestions WHERE customer_id IS NOT NULL')).rows);
    for (const s of rows.filter((x) => x.status === 'executed')) {
      const a = await asOwnerDb(() => q1('SELECT group_name FROM public.campaign_assignments WHERE campaign_id = $1 AND customer_id = $2', [s.campaign_id, s.customer_id]));
      assert.equal(s.result_metadata_json.group, a.group_name);
    }
    // nothing new on a second run
    const again = await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    assert.deepEqual([again.campaigns_created, again.campaigns_dispatched], [0, 0]);
  }, 'app_worker');
});

test('kill switch and quiet hours hold the campaign; it is sent on a later run', async () => {
  await asClaims(db, JOB, async () => {
    await prepare();
    await asOwnerDb(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = false WHERE seller_id = $1', [A]));
    const off = await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    assert.ok(off.campaigns_created > 0);
    assert.equal(off.campaigns_dispatched, 0);
    assert.ok((await suggestionCampaigns()).every((c) => c.status === 'approved'));
    assert.equal((await asOwnerDb(() => q1("SELECT count(*)::int n FROM public.smart_suggestions WHERE status = 'executed'"))).n, 0);
    await asOwnerDb(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    const night = await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, `${SEED_ANCHOR}T20:00:00Z`]); // 23:30 Tehran
    assert.equal(night.campaigns_dispatched, 0);
    const day = await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    assert.equal(day.campaigns_dispatched, off.campaigns_created);
  }, 'app_worker');
});

test('outcomes after 7 days: purchase, no purchase, held-out control; the ladder moves only on real failures', async () => {
  await asClaims(db, JOB, async () => {
    await prepare();
    // campaigns first (kill switch on, nothing sent), so the random control draw can be checked: the test needs two treated
    // winback customers (a buyer and a non-buyer); with a small audience the 20% control share can leave only one
    await asOwnerDb(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = false WHERE seller_id = $1', [A]));
    await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    await asRole(db, 'none', () => db.query(`UPDATE public.campaign_assignments a SET group_name = 'treatment'
      WHERE a.id IN (SELECT a2.id FROM public.campaign_assignments a2 JOIN public.smart_suggestions s ON s.campaign_id = a2.campaign_id AND s.customer_id = a2.customer_id
                     WHERE s.suggestion_type = 'winback' AND a2.group_name = 'control' ORDER BY a2.customer_id
                     LIMIT greatest(0, 2 - (SELECT count(*) FROM public.campaign_assignments a3 JOIN public.smart_suggestions s3
                                              ON s3.campaign_id = a3.campaign_id AND s3.customer_id = a3.customer_id
                                             WHERE s3.suggestion_type = 'winback' AND a3.group_name = 'treatment')))`), 'app_worker');
    await asOwnerDb(() => db.query('UPDATE public.messaging_settings SET messaging_enabled = true WHERE seller_id = $1', [A]));
    await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    const executed = await asOwnerDb(async () => (await db.query(
      "SELECT * FROM public.smart_suggestions WHERE status = 'executed' AND suggestion_type = 'winback' ORDER BY customer_id")).rows);
    const buyer = executed.find((s) => s.result_metadata_json.group === 'treatment');
    // the buyer purchases inside the window
    await asOwnerDb(() => db.query(`INSERT INTO public.invoices (seller_id, customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'OUT-1', 'completed', 900000, 900000, 300000, $3::timestamptz + interval '2 days')`, [A, buyer.customer_id, DISPATCH_AT]));
    assert.equal((await call('SELECT public.record_suggestion_outcomes($1::date) AS r', ['2026-10-05'])).outcomes_recorded, 0, 'window still open');
    const r = await call('SELECT public.record_suggestion_outcomes($1::date) AS r', [LATER]);
    assert.ok(r.outcomes_recorded >= executed.length);
    const log = (id) => asOwnerDb(() => q1("SELECT * FROM public.action_outcome_logs WHERE action_type = 'suggestion' AND action_id = $1", [id]));
    const bl = await log(buyer.id);
    assert.deepEqual([bl.outcome, bl.actual_purchase, Number(bl.actual_revenue), Number(bl.actual_net_profit), bl.next_action],
      ['positive', true, 900000, 300000, 'continue_lifecycle']);
    assert.ok(bl.observation_window_start && bl.observation_window_end && bl.expected_outcome.expected_net_profit !== undefined);
    const ctl = executed.find((s) => s.result_metadata_json.group === 'control');
    if (ctl) assert.deepEqual([(await log(ctl.id)).outcome, (await log(ctl.id)).next_action], ['held_out', 'none']);
    const loser = executed.find((s) => s.result_metadata_json.group === 'treatment' && s.id !== buyer.id);
    assert.deepEqual([(await log(loser.id)).outcome, (await log(loser.id)).next_action], ['not_positive', 'escalate:feedback_request']);
    // idempotent
    assert.equal((await call('SELECT public.record_suggestion_outcomes($1::date) AS r', [LATER])).outcomes_recorded, 0);
    // next generation: the failure climbs one step, the buyer and the control customer do not
    await call('SELECT public.generate_suggestions($1::date) AS r', [LATER]);
    const next = async (cust) => asOwnerDb(() => q1(
      "SELECT ladder_step FROM public.smart_suggestions WHERE customer_id = $1 AND idempotency_key LIKE $2", [cust, `%${LATER}`]));
    assert.equal((await next(loser.customer_id))?.ladder_step, 1);
    if (ctl) assert.notEqual((await next(ctl.customer_id))?.ladder_step, 1);
    // the suggestion campaigns are measured, so uplift evidence can learn from them
    assert.ok(r.campaigns_measured > 0);
  }, 'app_worker');
});

test('only the worker runs execution and outcomes', async () => {
  for (const f of ['public.execute_suggestions(date,timestamptz)', 'public.record_suggestion_outcomes(date)']) {
    for (const role of ['authenticated', 'anon']) {
      assert.equal((await q1('SELECT has_function_privilege($1, $2, \'EXECUTE\') AS x', [role, f])).x, false, `${role} ${f}`);
    }
  }
});

test('0050 budget: with a monthly budget only the best expected profit per toman runs; the rest waits, still approved', async () => {
  await asClaims(db, JOB, async () => {
    await prepare();
    const approved = await asOwnerDb(async () => (await db.query(`SELECT id, expected_net_profit, recommended_incentive, reason_metadata_json
      FROM public.smart_suggestions WHERE seller_id = $1 AND status = 'approved' AND campaign_id IS NULL AND customer_id IS NOT NULL`, [A])).rows);
    assert.ok(approved.length >= 3, `${approved.length} approved suggestions`);
    const st0 = await call('SELECT public.marketing_budget_status($1::timestamptz) AS r', [DISPATCH_AT]);
    assert.equal(st0.budget, null, 'no budget = no limit');
    // each message is priced by its SMS parts (0057), recorded on the suggestion; room for two and a half messages
    const msg = Number(approved[0].reason_metadata_json.message_cost);
    assert.ok(msg >= 100 && approved.every((a) => Number(a.reason_metadata_json.message_cost) === msg));
    const room = Math.round(2.5 * msg);
    await asOwnerDb(() => db.query('UPDATE public.messaging_settings SET monthly_marketing_budget = $1 WHERE seller_id = $2', [Number(st0.spent) + room, A]));
    const st = await call('SELECT public.marketing_budget_status($1::timestamptz) AS r', [DISPATCH_AT]);
    assert.equal(Number(st.remaining), room);
    const r = await call('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT]);
    assert.ok(r.waiting_for_budget > 0);
    const taken = await asOwnerDb(async () => (await db.query(`SELECT id FROM public.smart_suggestions WHERE id = ANY ($1) AND campaign_id IS NOT NULL`,
      [approved.map((a) => a.id)])).rows.map((x) => x.id));
    // independent ranking: expected net profit per toman of cost, then id
    const cost = (s) => msg + (s.recommended_incentive === 'wallet_credit' ? Number(s.reason_metadata_json.wallet?.credit_amount ?? 0)
      : s.recommended_incentive === 'discount' ? (Number(s.reason_metadata_json.discount?.discount_pct ?? 0) / 100) * Number(s.reason_metadata_json.aov ?? 0) : 0);
    const ranked = [...approved].sort((a, b) => Number(b.expected_net_profit) / cost(b) - Number(a.expected_net_profit) / cost(a) || (a.id < b.id ? -1 : 1));
    // greedy that skips what does not fit and goes on, positive expected profit only (0058)
    let left = room;
    const expect = ranked.filter((s) => {
      if (Number(s.expected_net_profit) > 0 && cost(s) <= left) { left -= cost(s); return true; }
      return false;
    }).map((s) => s.id).sort();
    assert.deepEqual([...taken].sort(), expect);
    const waiting = await asOwnerDb(async () => (await db.query(`SELECT count(*)::int n FROM public.smart_suggestions WHERE id = ANY ($1) AND status = 'approved' AND campaign_id IS NULL`,
      [approved.map((a) => a.id)])).rows[0].n);
    assert.equal(waiting, approved.length - expect.length);
  });
});
