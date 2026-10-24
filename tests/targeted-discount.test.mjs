// Migration 0025: ladder step "targeted discount" priced and executed through a campaign (GR-06, GR-07).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, ignorePriceSensitivity, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const NOW = '2026-10-01T07:00:00Z';
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const r = async (sql, params) => (await q1(sql, params)).r;
const asWorker = async (fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
  await db.query('SET LOCAL ROLE app_worker');
  const out = await fn();
  await db.query('SET LOCAL ROLE authenticated');
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
  return out;
};

/** At Risk customers nobody messaged in the last 7 days, each with three earlier no-purchase actions (-> ladder step 3). */
async function stepThreeSuggestions() {
  await asRole(db, 'none', () => clearSuggestions(db));
  const ids = (await db.query(
    `SELECT r.customer_id FROM public.customer_rfm($1::date) r WHERE r.seller_id = $2 AND r.segment = 'At Risk'
        AND NOT EXISTS (SELECT 1 FROM public.campaign_logs l WHERE l.customer_id = r.customer_id
                         AND l.status NOT IN ('suppressed', 'failed') AND l.queued_at > app.day_start($1::date) - interval '7 days')`,
    [SEED_ANCHOR, A])).rows.map((x) => x.customer_id);
  await asRole(db, 'none', async () => {
    for (const c of ids) {
      for (let i = 0; i < 3; i++) {
        await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status,
          idempotency_key, expires_at, executed_at, result_type)
          VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'low', 'sms', 'empathetic', 'none', 'executed',
                  $3, now(), now() - interval '20 days', 'no_purchase')`, [A, c, `old:${c}:${i}`]);
      }
    }
  });
  await asWorker(() => db.query('SELECT public.generate_suggestions($1::date)', [SEED_ANCHOR]));
  return (await db.query(
    "SELECT id, customer_id, reason_metadata_json, expected_net_profit FROM public.smart_suggestions WHERE ladder_step = 3 AND status = 'pending_approval'")).rows;
}

test('targeted discount: priced with organic buyers, approved twice by the owner, stated honestly, then sent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query(
      'UPDATE public.messaging_settings SET messaging_enabled = true, targeted_discount_pct = 2 WHERE seller_id = $1', [A]));
    // pricing under test, not sensitivity: everyone's sensitivity is unknown (0029)
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A));
    const pending = await stepThreeSuggestions();
    assert.ok(pending.length > 0, 'precondition: step-3 discount suggestions');
    for (const p of pending) {
      assert.ok(Number(p.expected_net_profit) > 0);
      assert.equal(p.reason_metadata_json.discount.uplift.incentive, 'discount');
    }
    // nothing runs before the owner decides
    await asWorker(() => r('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, NOW]));   // other, low-risk suggestions run
    assert.equal((await q1("SELECT count(*)::int n FROM public.campaigns WHERE incentive_type = 'discount' AND inclusion_rules ->> 'source' = 'smart_suggestions'")).n, 0);
    for (const p of pending) await db.query("SELECT public.decide_suggestion($1, true, 'تأیید')", [p.id]);

    // groups come from a hash of the (random) campaign id: with a small audience everyone can land in control, and an
    // empty treatment has nothing to price, so retry from a savepoint until the treatment group is not empty
    let e1;
    for (let i = 0; ; i++) {
      await db.query('SAVEPOINT exec1');
      e1 = await asWorker(() => r('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, NOW]));
      const t = await asRole(db, 'none', () => q1(`SELECT count(*)::int n FROM public.campaign_assignments a JOIN public.campaigns c ON c.id = a.campaign_id
        WHERE c.incentive_type = 'discount' AND c.inclusion_rules ->> 'source' = 'smart_suggestions' AND a.group_name = 'treatment'`));
      if (t.n > 0 || i >= 9) break;
      await db.query('ROLLBACK TO SAVEPOINT exec1');
    }
    assert.equal(e1.campaigns_created, 1);
    assert.equal(e1.waiting_for_wallet_or_discount_support, 0);
    const c = await q1(`SELECT id, status, incentive_type, incentive_discount_pct, message, risk, control_group_pct FROM public.campaigns
      WHERE incentive_type = 'discount' AND inclusion_rules ->> 'source' = 'smart_suggestions'`);
    assert.deepEqual([c.incentive_type, Number(c.incentive_discount_pct), c.control_group_pct], ['discount', 2, 20]);
    assert.equal(c.status, 'pending_approval', 'GR-07: the owner approves the discount campaign too');
    assert.ok(c.risk.approval_triggers.includes('incentive'));
    assert.ok(Number(c.risk.incentive_estimate.expected_delta_net_profit) > 0, 'the campaign gate re-checks GR-06');
    assert.ok(c.message.includes('۲ درصد تخفیف') && c.message.includes('۷ روز'), c.message);
    assert.deepEqual(await r('SELECT app.message_claims($1) AS r', [c.message]), []);

    await db.query("SELECT public.decide_campaign($1, true, 'تخفیف کوچک، بررسی شد')", [c.id]);
    const e2 = await asWorker(() => r('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, NOW]));
    assert.equal(e2.campaigns_dispatched, 1);
    const groups = await q1(`SELECT count(*) FILTER (WHERE a.group_name = 'treatment')::int t, count(l.id) FILTER (WHERE a.group_name = 'control')::int control_msgs
      FROM public.campaign_assignments a LEFT JOIN public.campaign_logs l ON l.campaign_id = a.campaign_id AND l.customer_id = a.customer_id
      WHERE a.campaign_id = $1`, [c.id]);
    assert.equal(groups.control_msgs, 0, 'the control group never gets the offer');
    assert.ok(groups.t > 0);
  });
});

test('a discount the campaign gate finds unprofitable is cancelled with its reason, never sent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await asRole(db, 'none', () => db.query(
      'UPDATE public.messaging_settings SET messaging_enabled = true, targeted_discount_pct = 2 WHERE seller_id = $1', [A]));
    // pricing under test, not sensitivity: everyone's sensitivity is unknown (0029)
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A));
    const pending = await stepThreeSuggestions();
    for (const p of pending) await db.query("SELECT public.decide_suggestion($1, true, 'تأیید')", [p.id]);
    // between approval and execution the margin assumption collapses: max discount now 0 (the gate refuses any discount)
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET max_discount_pct = 0, large_discount_pct = 0 WHERE seller_id = $1', [A]));
    const e = await asWorker(() => r('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, NOW]));
    assert.equal(e.campaigns_rejected, 1);
    const notes = (await db.query('SELECT status, decision_note FROM public.smart_suggestions WHERE ladder_step = 3 AND id = ANY ($1)',
      [pending.map((p) => p.id)])).rows;
    assert.ok(notes.every((n) => n.status === 'cancelled' && n.decision_note.startsWith('campaign rejected:')), JSON.stringify(notes[0]));
    assert.equal((await q1("SELECT count(*)::int n FROM public.campaign_logs l JOIN public.campaigns c ON c.id = l.campaign_id WHERE c.incentive_type = 'discount' AND c.inclusion_rules ->> 'source' = 'smart_suggestions'")).n, 0);
  });
});
