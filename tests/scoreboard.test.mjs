// Migration 0107: measured incremental net profit per kind of action, and the owner's switch that stops a kind.
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { getCampaignEfficiency } from '../src/modules/uplift/index.ts';
import { seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf, tenant } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

/** n measured campaigns made from suggestions of one type, with the given ΔNetProfit and 95% bounds */
async function measured(type, results) {
  await asRole(db, 'none', async () => {
    const cust = (await db.query('SELECT id FROM public.customers WHERE seller_id = $1 ORDER BY id LIMIT 1', [A])).rows[0].id;
    for (const [i, [d, lo, hi, outcome, cost=1000]] of results.entries()) {
      const c = await q1(`INSERT INTO public.campaigns (seller_id, name, objective, audience, message, channel, control_group_pct, attribution_window_days, status)
        VALUES ($1, $2, 'retention', '{"segments":[]}', 'سلام', 'sms', 20, 7, 'draft') RETURNING id`, [A, `sb-${type}-${i}`]);
      // a measured campaign without running the whole flow: the status guard is a trigger, skipped for this one update
      await db.query('SET LOCAL session_replication_role = replica');
      await db.query("UPDATE public.campaigns SET status = 'measured' WHERE id = $1", [c.id]);
      await db.query('SET LOCAL session_replication_role = origin');
      await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
          reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level, recommended_channel,
          recommended_tone, recommended_incentive, status, idempotency_key, expires_at, campaign_id)
        VALUES ($1, $2, 'customer', $3, 't', 'd', 'r', '{}', 1, 0, 0, 0, 'low', 'sms', 'welcoming', 'none', 'executed', $4, now() + interval '1 day', $5)`,
        [A, cust, type, `sb:${type}:${i}`, c.id]);
      await db.query(`INSERT INTO public.action_outcome_logs (seller_id, action_id, action_type, outcome, measured_at, evidence)
        VALUES ($1, $2, 'campaign', $3, now(), $4)`, [A, c.id, outcome,
        JSON.stringify({ delta_net_profit: d, delta_net_profit_95: [lo, hi], message_cost: cost, wallet_cost: 0, treatment: { customers: 40 } })]);
    }
  });
}
const row = (kind) => q1('SELECT * FROM public.action_scoreboard(365) WHERE kind = $1', [kind]);

test('verdicts from summed measured outcomes: pays, loses, unclear', async () => {
  await asClaims(db, ownerOf(A), async () => {
    // the CI jobs may already have measured campaigns of a kind: the sums below are compared with what was there before
    const before = await row('welcome');
    const num = (x, k) => Number(x?.[k] ?? 0);
    await measured('welcome', [[500000, 100000, 900000, 'positive'], [200000, 10000, 400000, 'positive']]);
    await measured('vip_care', [[-50000, -300000, 200000, 'not_positive'], [-10000, -200000, 150000, 'not_positive'], [0, -100000, 100000, 'not_positive']]);
    await measured('cross_sell', [[100000, -200000, 400000, 'not_positive']]);
    const w = await row('welcome');
    assert.equal(w.verdict, 'pays');
    assert.deepEqual([num(w, 'incremental_net_profit') - num(before, 'incremental_net_profit'), num(w, 'cost') - num(before, 'cost'),
      num(w, 'treated') - num(before, 'treated')], [700000, 2000, 80]);
    if (!before) assert.equal(Number(w.low_95), 110000);
    assert.equal((await row('vip_care')).verdict, 'loses', 'three measured, none positive, total not above zero');
    assert.equal((await row('cross_sell')).verdict, 'unclear');
  });
});

test('switched off: a reason is needed; approved suggestions of that kind are cancelled with the note; on again', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await measured('vip_care', [[-50000, -300000, -1000, 'not_positive']]);
    await expectSqlError(db, "SELECT public.set_action_kind('vip_care', false, NULL)", [], 'P0001');
    await db.query("SELECT public.set_action_kind('vip_care', false, 'سه بار سود نداد')");
    assert.equal((await row('vip_care')).enabled, false);
    const cust = await q1('SELECT id FROM public.customers ORDER BY id LIMIT 1');
    await asRole(db, 'none', () => db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
        reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level, recommended_channel,
        recommended_tone, recommended_incentive, status, idempotency_key, expires_at)
      VALUES ($1, $2, 'customer', 'vip_care', 't', 'd', 'r', '{}', 1, 0, 0, 0, 'low', 'sms', 'exclusive', 'none', 'approved', 'sb:off', now() + interval '1 day')`, [A, cust.id]));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: '00000000-0000-0000-0000-00000000a0b5', role: 'authenticated', seller_id: A })]);
    await asRole(db, 'app_worker', () => db.query("SELECT public.execute_suggestions(current_date, now())"));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const s = await q1("SELECT status, decision_note FROM public.smart_suggestions WHERE idempotency_key = 'sb:off'");
    assert.deepEqual(s, { status: 'cancelled', decision_note: 'switched off by the owner (profit scoreboard)' });
    await db.query("SELECT public.set_action_kind('vip_care', true)");
    assert.equal((await row('vip_care')).enabled, true);
  });
});

test('only the owner switches; staff reads; another store sees nothing of it', async () => {
  await asClaims(db, tenant(A), async () => {
    await expectSqlError(db, "SELECT public.set_action_kind('welcome', false, 'x')", [], '42501');
  });
  await asClaims(db, ownerOf(A), async () => {
    await db.query("SELECT public.set_action_kind('welcome', false, 'آزمون')");
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    assert.equal((await q1('SELECT count(*)::int n FROM public.action_kind_switches')).n, 0);
  });
});

test('efficiency compares the same outcomes and excludes unknown, zero and disabled costs', async()=>{
  await asClaims(db,ownerOf(A),async()=>{
    // Isolate this store's synthetic cohort from pre-existing campaigns.
    await asRole(db,'none',()=>db.query("UPDATE public.campaigns SET created_at=now()-interval '400 days' WHERE seller_id=$1",[A]));
    await measured('welcome',[[3000,2000,4000,'positive',1000],[0,0,0,'insufficient_sample',9000]]);
    await measured('vip_care',[[900,600,1200,'positive',100]]);
    await measured('cross_sell',[[900,600,1200,'positive',0]]);
    await measured('second_purchase',[[900,600,1200,'positive',null],[900,600,1200,'positive',100]]);
    assert.deepEqual((await getCampaignEfficiency(db)).map(r=>[r.kind,r.campaigns,r.cost,r.lower_per_toman]),
      [['vip_care',1,100,6],['welcome',1,1000,2]]);
    await db.query("SELECT public.set_action_kind('vip_care',false,'آزمون')");
    assert.deepEqual((await getCampaignEfficiency(db)).map(r=>r.kind),['welcome']);
  });
});
