// Migration 0024: wallet-credit campaigns and the ladder's wallet step (PDF §12, §14, §15; GR-06, GR-07).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, ignorePriceSensitivity, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const NOW = '2026-10-01T07:00:00Z';                       // 10:30 Tehran, outside quiet hours
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
/** worker call with the job claim, back to the owner afterwards */
const asWorker = async (fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  await db.query('SET LOCAL ROLE app_worker');
  const out = await fn();                                 // an error propagates as is (no cleanup query on an aborted transaction)
  await db.query('SET LOCAL ROLE authenticated');
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return out;
};
const settings = (sql) => asRole(db, 'none', () => db.query(`UPDATE public.messaging_settings SET ${sql} WHERE seller_id = $1`, [A]));

/**
 * The control/treatment split hashes the campaign id, so a random id could leave a small audience's control group
 * empty and the test flaky; a fixed id per call (in file order) keeps the split the same on every run.
 */
let campaignNo = 0;
const walletCampaign = async (credit, extra = {}) => (await asRole(db, 'none', () => q1(
  `INSERT INTO public.campaigns (id, seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days,
     incentive_type, incentive_wallet_amount, incentive_valid_days, expected_uplift_pct, budget)
   VALUES ($5, $6, 'کیف پول آزمون', 'winback', '{"segments":["At Risk","Churned"]}', $1, 'sms', 20, 7, 'wallet_credit', $2, 14, $3, $4)
   RETURNING id`, [
    `سلام، نگارین اعتبار ${credit} تومانی در کیف پول شما شارژ کرد که ۱۴ روز برای خرید بعدی قابل استفاده است.`,
    credit, extra.uplift ?? 5, extra.budget ?? null, seedUuid(`test:wallet-campaigns:campaign:${++campaignNo}`), A]))).id;
/**
 * A spend two days after the dispatch (inside the credit's validity and the attribution window). Dated on purpose:
 * with the real clock the 14-day credit of 2026-10-01 is expired after 2026-10-15 and the test broke by date.
 */
const SPEND_AT = '2026-10-03T10:00:00Z';
const spendAt = (customer, amount) => asRole(db, 'app_definer', () => db.query(
  "SELECT app.wallet_debit_at($1, $2, $3, 'خرید با اعتبار', 'manual', NULL, $4, $5::timestamptz)",
  [A, customer, amount, `test-${randomUUID()}`, SPEND_AT]));
const submit = (id) => asWorker(() => r("SELECT app.submit_campaign_at($1, '2026-10-01') AS r", [id]));
const dispatch = (id, at = NOW) => asWorker(() => r('SELECT app.dispatch_campaign_at($1, $2::timestamptz) AS r', [id, at]));
const campaignCredits = (id) => db.query(
  `SELECT a.customer_id, t.amount, t.expires_at FROM public.wallet_transactions t JOIN public.wallet_accounts a ON a.id = t.wallet_account_id
    WHERE t.transaction_type = 'credit' AND t.source_entity_type = 'campaign' AND t.source_entity_id = $1`, [id]).then((x) => x.rows);

test('GR-06: a wallet credit is refused when organic buyers would eat the profit; a small one passes but waits for the owner', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const big = await walletCampaign(2_000_000);
    const rb = await submit(big);
    assert.deepEqual([rb.accepted, rb.reason], [false, 'non_incremental_profit']);
    assert.ok(Number(rb.estimate.expected_credit_spent) > 0, 'organic buyers are assumed to spend the credit');
    assert.ok(rb.estimate.formula.includes('p1·credit'));

    const small = await walletCampaign(10_000);
    const rs = await submit(small);
    assert.equal(rs.accepted, true, JSON.stringify(rs));
    assert.equal(rs.status, 'pending_approval');
    assert.ok(rs.approval_triggers.includes('incentive'));
    assert.ok(Number(rs.incentive_estimate.expected_delta_net_profit) > 0);
    assert.equal(rs.incentive_estimate.uplift.source, 'asserted_unproven');
  });
});

test('the budget covers message cost plus every treated customer\'s credit', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const id = await walletCampaign(10_000, { budget: 15_000 });
    const res = await submit(id);
    assert.deepEqual([res.accepted, res.reason], [false, 'over_budget']);
    assert.ok(Number(res.wallet_exposure) >= 10_000);
  });
});

test('dispatch credits only queued treatment customers, once; control never gets a credit; the cost is measured', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await settings('messaging_enabled = true');
    const id = await walletCampaign(10_000);
    assert.equal((await submit(id)).status, 'pending_approval');
    await db.query("SELECT public.decide_campaign($1, true, 'اعتبار کوچک، بررسی شد')", [id]);
    const d1 = await dispatch(id);
    const d2 = await dispatch(id, '2026-10-01T07:05:00Z');
    assert.equal(d1.dispatched, true);
    assert.ok(d1.wallet_credited > 0);
    assert.equal(d2.wallet_credited, 0, 're-dispatch credits nobody twice (GR-04)');

    const credits = await campaignCredits(id);
    const groups = new Map((await db.query('SELECT customer_id, group_name FROM public.campaign_assignments WHERE campaign_id = $1', [id]))
      .rows.map((x) => [x.customer_id, x.group_name]));
    const queued = new Set((await db.query("SELECT customer_id FROM public.campaign_logs WHERE campaign_id = $1 AND status <> 'suppressed'", [id]))
      .rows.map((x) => x.customer_id));
    assert.equal(credits.length, queued.size);
    for (const c of credits) {
      assert.equal(groups.get(c.customer_id), 'treatment', 'the control group never gets the treatment');
      assert.ok(queued.has(c.customer_id));
      assert.equal(Number(c.amount), 10_000);
      assert.equal(new Date(c.expires_at).toISOString(), new Date(Date.parse(NOW) + 14 * 86_400_000).toISOString());
    }
    assert.ok([...groups.values()].includes('control'), 'the fixed campaign id puts customers in both groups');

    // one treated customer spends 8,000 of it; the measurement charges that to the campaign
    const spender = credits[0].customer_id;
    await spendAt(spender, 8000);
    const m = await asWorker(() => r("SELECT app.measure_campaign_at($1, '2026-10-09') AS r", [id]));
    assert.equal(Number(m.wallet_cost), 8_000);
    assert.equal(Number(m.delta_net_profit), Number(m.incremental_net_profit) - Number(m.message_cost) - 8_000);
  });
});

test('ladder step 2 end to end: owner approves the suggestion and the campaign; treatment is credited; outcome records wallet_used', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await settings('messaging_enabled = true, wallet_credit_pct_of_aov = 1');
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A));
    await asRole(db, 'none', () => clearSuggestions(db));
    // customers At Risk with two earlier no-purchase actions -> step 2
    // not messaged in the last 7 days (the campaign excludes those: recently_messaged_days = 7)
    const atRisk = (await db.query(
      `SELECT r.customer_id FROM public.customer_rfm($1::date) r WHERE r.seller_id = $2 AND r.segment IN ('At Risk', 'Churned')
          AND NOT EXISTS (SELECT 1 FROM public.campaign_logs l WHERE l.customer_id = r.customer_id
                           AND l.status NOT IN ('suppressed', 'failed') AND l.queued_at > app.day_start($1::date) - interval '7 days')
        ORDER BY r.customer_id`, [SEED_ANCHOR, A])).rows
      .map((x) => x.customer_id);
    await asRole(db, 'none', async () => {
      for (const c of atRisk) {
        for (let i = 0; i < 2; i++) {
          await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
            reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status,
            idempotency_key, expires_at, executed_at, result_type)
            VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'low', 'sms', 'empathetic', 'none', 'executed',
                    $3, now(), now() - interval '20 days', 'no_purchase')`, [A, c, `old:${c}:${i}`]);
        }
      }
    });
    await asWorker(() => db.query('SELECT public.generate_suggestions($1::date)', [SEED_ANCHOR]));
    const pending = (await db.query(
      "SELECT id, reason_metadata_json FROM public.smart_suggestions WHERE recommended_incentive = 'wallet_credit' AND status = 'pending_approval'")).rows;
    assert.ok(pending.length > 0, 'precondition: some step-2 wallet suggestions');
    for (const p of pending) await db.query("SELECT public.decide_suggestion($1, true, 'تأیید')", [p.id]);
    const credits = new Set(pending.map((p) => Number(p.reason_metadata_json.wallet.credit_amount)));

    const e1 = await asWorker(() => r('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, NOW]));
    assert.ok(e1.campaigns_created > 0);
    const all = (await db.query(
      "SELECT id, status, decision_note, risk, incentive_type, incentive_wallet_amount, message FROM public.campaigns WHERE incentive_type = 'wallet_credit' AND inclusion_rules ->> 'source' = 'smart_suggestions'")).rows;
    // one campaign per credit amount: a one-customer campaign whose customer lands in the random 20% control group
    // treats nobody, so GR-06 rightly rejects it (no incremental profit is possible) and it stays a draft
    for (const c of all.filter((x) => x.status === 'draft')) {
      assert.equal(c.decision_note, 'non_incremental_profit');
      assert.equal(Number(c.risk.incentive_estimate.treated_customers), 0, 'only an empty treatment arm is rejected here');
    }
    const camps = all.filter((x) => x.status !== 'draft');
    assert.ok(camps.length > 0);
    for (const c of camps) {
      assert.equal(c.status, 'pending_approval', 'the owner also approves the campaign: text and total exposure (GR-07)');
      const amount = Number(c.incentive_wallet_amount);
      assert.ok(credits.has(amount), `${amount} is one of the approved suggestions' credits`);
      assert.ok(c.message.includes(`${amount.toLocaleString('fa-IR')} تومان اعتبار خرید`), c.message);
      assert.match(c.message, /۱۴ روز/);
      assert.deepEqual(await r("SELECT app.message_claims($1) AS r", [c.message]), []);
    }
    assert.equal((await campaignCredits(camps[0].id)).length, 0, 'nothing is credited before the campaign is approved');
    // a tiny audience can land entirely in the random 20% control group; then nobody is credited and the
    // crediting path is not exercised. Move one customer to treatment (the rest stay in control for the check below).
    const treated = await q1("SELECT count(*)::int n FROM public.campaign_assignments WHERE campaign_id = ANY ($1) AND group_name = 'treatment'", [camps.map((c) => c.id)]);
    if (treated.n === 0) {
      await asRole(db, 'none', () => db.query(`UPDATE public.campaign_assignments SET group_name = 'treatment'
        WHERE id = (SELECT id FROM public.campaign_assignments WHERE campaign_id = ANY ($1) AND group_name = 'control' ORDER BY id LIMIT 1)`,
        [camps.map((c) => c.id)]));
    }
    for (const c of camps) await db.query("SELECT public.decide_campaign($1, true, 'اعتبار کوچک')", [c.id]);
    const e2 = await asWorker(() => r('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, NOW]));
    assert.equal(e2.campaigns_dispatched, camps.length);

    const credited = (await Promise.all(camps.map((c) => campaignCredits(c.id)))).flat();
    assert.ok(credited.length > 0);
    // a treated customer spends 5,000; after the window the outcome records it
    const spender = credited[0].customer_id;
    await spendAt(spender, 5000);
    await asWorker(() => db.query("SELECT public.record_suggestion_outcomes('2026-10-09')"));
    const o = await q1(`SELECT o.wallet_used, o.incentive_type FROM public.action_outcome_logs o
      JOIN public.smart_suggestions s ON s.id = o.suggestion_id WHERE s.customer_id = $1 AND o.action_type = 'suggestion'`, [spender]);
    assert.deepEqual([Number(o.wallet_used), o.incentive_type], [5_000, 'wallet_credit']);
    // control customers of these campaigns got nothing
    const ctl = await q1(`SELECT count(*)::int n FROM public.campaign_assignments a
      JOIN public.wallet_accounts w ON w.customer_id = a.customer_id
      JOIN public.wallet_transactions t ON t.wallet_account_id = w.id AND t.source_entity_id = a.campaign_id
      WHERE a.campaign_id = ANY ($1) AND a.group_name = 'control'`, [camps.map((c) => c.id)]);
    assert.equal(ctl.n, 0);
  });
});
