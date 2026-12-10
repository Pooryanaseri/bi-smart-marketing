// Migration 0047: message fatigue. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { getDecisionInputs } from '../src/modules/goals/decision-review.ts';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const MSG = 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.';

async function fixture(sql, params) {
  await asRole(db, 'none', async () => {
    await db.query('SET LOCAL session_replication_role = replica');
    try { await db.query(sql, params); } finally { await db.query('SET LOCAL session_replication_role = origin'); }
  });
}
const campaign = async () => (await q1(`INSERT INTO public.campaigns (name, objective, audience, message, channel, control_group_pct, attribution_window_days, incentive_type)
  VALUES ('خستگی', 'retention', '{"segments": []}', $1, 'sms', 20, 14, 'none') RETURNING id`, [MSG])).id;
/** a sent marketing message to the customer at a time */
async function sent(customer, at) {
  await fixture(`INSERT INTO public.campaign_logs (seller_id, campaign_id, customer_id, status, queued_at, sent_at, idempotency_key)
    VALUES ($1, $2, $3, 'sent', $4::timestamptz, $4::timestamptz, $5)`, [A, await campaign(), customer, at, `fat-${randomUUID()}`]);
}
const fatigue = (c, at) => asRole(db, 'none', async () => (await q1('SELECT app.message_fatigue($1, $2, $3::timestamptz) AS f', [A, c, at])).f);

test('three unanswered messages in a row rest the customer for the cooldown; a purchase after a message resets the streak', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = (await q1("INSERT INTO public.customers (code, phone, consent_sms) VALUES ($1, '+989120000002', true) RETURNING id", [`FT-${randomUUID().slice(0, 8)}`])).id;
    await sent(c, '2026-08-01T08:00:00Z');
    await sent(c, '2026-08-20T08:00:00Z');
    let f = await fatigue(c, '2026-09-01T00:00:00Z');
    assert.deepEqual([Number(f.unanswered_in_a_row), f.fatigued], [2, false]);
    await sent(c, '2026-09-10T08:00:00Z');
    f = await fatigue(c, '2026-09-20T00:00:00Z');
    assert.deepEqual([Number(f.unanswered_in_a_row), f.fatigued], [3, true]);
    assert.equal(new Date(f.resting_until).toISOString(), '2026-10-10T08:00:00.000Z', '30 days after the last message');
    assert.equal((await fatigue(c, '2026-10-11T00:00:00Z')).fatigued, false, 'rested: may be messaged again');
    // a purchase within 7 days of the 2nd message: only the 3rd is unanswered since then
    await db.query(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'completed', 400000, 400000, 100000, '2026-08-22T10:00:00Z')`, [c, `FT-${randomUUID().slice(0, 8)}`]);
    f = await fatigue(c, '2026-09-20T00:00:00Z');
    assert.deepEqual([Number(f.unanswered_in_a_row), f.fatigued], [1, false]);
    // off when the setting is 0
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET fatigue_max_unanswered = 0 WHERE seller_id = $1', [A]));
    assert.equal((await fatigue(c, '2026-09-20T00:00:00Z')).fatigued, false);
  });
});

test('a resting customer is excluded from a new campaign (reason message_fatigue)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // a customer with SMS consent and a phone (consent itself is only granted with evidence)
    const c = (await db.query(`SELECT r.customer_id FROM public.customer_rfm($1::date) r JOIN public.customers cu ON cu.id = r.customer_id
      WHERE cu.consent_sms AND coalesce(cu.phone, '') <> '' AND NOT cu.archived_for_marketing ORDER BY r.customer_id LIMIT 1`, [SEED_ANCHOR])).rows[0].customer_id;
    for (const d of ['2026-08-10', '2026-08-25', '2026-09-15']) await sent(c, `${d}T08:00:00Z`);
    const f = await fatigue(c, `${SEED_ANCHOR}T00:00:00Z`);
    const id = await campaign();
    await asRole(db, 'app_worker', () => db.query('SELECT app.submit_campaign_at($1, $2::date)', [id, SEED_ANCHOR]));
    const a = await q1('SELECT group_name, exclusion_reason FROM public.campaign_assignments WHERE campaign_id = $1 AND customer_id = $2', [id, c]);
    assert.equal(f.fatigued, true, JSON.stringify(f));
    assert.equal(a.exclusion_reason, 'message_fatigue');
  });
});

test('0058: a message is judged only after its 7-day answer window; later purchases do not leak into a past evaluation', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`FT-${randomUUID().slice(0, 6)}`])).id;
    await sent(c, '2026-08-01T08:00:00Z');
    await sent(c, '2026-08-20T08:00:00Z');
    await sent(c, '2026-09-30T23:00:00Z');                 // one hour before the evaluation
    const f = await fatigue(c, '2026-10-01T00:00:00Z');
    assert.equal(f.unanswered_in_a_row, 2, 'the last message still has time to be answered');
    assert.equal(f.fatigued, false);
    // a week later it counts
    assert.equal((await fatigue(c, '2026-10-08T00:00:00Z')).fatigued, true);
    // a purchase after the evaluation time does not answer anything as of that time
    await q1(`INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
      VALUES ($1, $2, 'completed', 1000, 1000, 100, '2026-10-03T10:00:00Z') RETURNING id`, [c, `FT-${randomUUID().slice(0, 8)}`]);
    assert.equal((await fatigue(c, '2026-10-02T00:00:00Z')).unanswered_in_a_row, 2);
    assert.equal((await fatigue(c, '2026-10-08T00:00:00Z')).unanswered_in_a_row, 0, 'answered within its window');
  });
});

test('goal actions respect the store pause and the customer cooldown before ranking', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const {id} = await q1("INSERT INTO public.customers (code,phone,consent_sms) VALUES ($1,'+989120000009',true) RETURNING id", [randomUUID()]);
    await asRole(db,'none',async () => {
      await db.query("UPDATE public.smart_suggestions SET expires_at=now() WHERE seller_id=$1 AND status='pending_approval'",[A]);
      await db.query("UPDATE public.messaging_settings SET messaging_enabled=true, global_holdout_pct=0, fatigue_max_unanswered=1, fatigue_cooldown_days=30, monthly_marketing_budget=NULL WHERE seller_id=$1",[A]);
      await db.query(`INSERT INTO public.smart_suggestions
        (seller_id,customer_id,engine,suggestion_type,title,description,reason_code,reason_metadata_json,confidence_score,
        expected_revenue,expected_cost,expected_net_profit,risk_level,recommended_channel,recommended_tone,recommended_incentive,
        status,idempotency_key,expires_at) VALUES ($1,$2,'customer','winback','test','d','segment_at_risk','{}',1,
        1000,1,200,'low','sms','empathetic','none','pending_approval',$3,now()+interval '1 day')`,[A,id,randomUUID()]);
    });
    const read = () => getDecisionInputs(db,1000);
    assert.deepEqual((await read()).offers.map(o => o.customer),[id]);
    const {at} = await q1("SELECT now()-interval '10 days' AS at");
    await sent(id,at);
    assert.deepEqual((await read()).offers,[]);
    await asRole(db,'none',() => db.query("UPDATE public.messaging_settings SET fatigue_cooldown_days=8 WHERE seller_id=$1",[A]));
    assert.deepEqual((await read()).offers.map(o => o.customer),[id]);
    await asRole(db,'none',() => db.query("UPDATE public.messaging_settings SET messaging_enabled=false WHERE seller_id=$1",[A]));
    const paused = await read();
    assert.equal(paused.messagingEnabled,false);
    assert.deepEqual(paused.offers,[]);
  });
});
