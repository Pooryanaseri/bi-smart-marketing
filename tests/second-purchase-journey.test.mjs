// Migration 0083: the first -> second purchase journey (welcome once, one reminder at the store's typical gap, stop),
// and VIP care at most every 90 days. Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
const DISPATCH_AT = `${SEED_ANCHOR}T07:00:00Z`;                 // 10:30 Tehran, outside quiet hours
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const generate = (asOf = SEED_ANCHOR) => asRole(db, 'app_worker', async () =>
  (await q1('SELECT public.generate_suggestions($1::date) AS r', [asOf])).r, 'app_worker');
const admin = (fn) => asRole(db, 'none', fn, 'app_worker');
const ofType = (type, seller = A) => admin(async () =>
  (await db.query('SELECT * FROM public.smart_suggestions WHERE seller_id = $1 AND suggestion_type = $2', [seller, type])).rows);
const clear = () => admin(() => clearSuggestions(db));
/** what the journey remembers: a suggestion executed (sent or held out) */
const markExecuted = (type) => admin(() => db.query(
  "UPDATE public.smart_suggestions SET status = 'executed', executed_at = now() WHERE seller_id = $1 AND suggestion_type = $2", [A, type]));

/** independent median of first -> second valid completed purchase (days), first purchases of the last 730 days */
async function medianGap(seller) {
  const rows = (await admin(() => db.query(`SELECT customer_id, purchased_at FROM public.v_valid_invoices
    WHERE seller_id = $1 AND status = 'completed' AND customer_id IS NOT NULL AND purchased_at < app.day_start($2::date)
    ORDER BY customer_id, purchased_at, id`, [seller, SEED_ANCHOR]))).rows;
  const by = new Map();
  for (const r of rows) (by.get(r.customer_id) ?? by.set(r.customer_id, []).get(r.customer_id)).push(new Date(r.purchased_at).getTime());
  const start = (await admin(() => q1("SELECT extract(epoch FROM app.day_start($1::date) - interval '730 days') * 1000 AS t", [SEED_ANCHOR]))).t;
  const gaps = [...by.values()].filter((t) => t[0] >= Number(start) && t.length >= 2).map((t) => (t[1] - t[0]) / 86_400_000).sort((a, b) => a - b);
  const k = gaps.length;
  if (k === 0) return { k, median: null };
  const pos = (k - 1) / 2;                                       // percentile_cont(0.5)
  return { k, median: gaps[Math.floor(pos)] + (gaps[Math.ceil(pos)] - gaps[Math.floor(pos)]) * (pos - Math.floor(pos)) };
}

test('the typical gap is the median first -> second purchase, kept within 7..120; 30 days on too little data', async () => {
  await asClaims(db, JOB(A), async () => {
    const g = (await admin(() => q1('SELECT app.second_purchase_gap($1, $2::date) AS g', [A, SEED_ANCHOR]))).g;
    const m = await medianGap(A);
    assert.equal(g.second_purchases, m.k);
    assert.ok(m.k >= 20, 'the seed has enough second purchases');
    assert.equal(g.source, 'median');
    assert.equal(Number(g.median_days), Math.round(m.median * 10) / 10);
    assert.equal(g.days, Math.min(120, Math.max(7, Math.round(m.median))));
    assert.ok(Number(g.p25_days) <= Number(g.median_days) && Number(g.median_days) <= Number(g.p75_days));
    assert.ok(g.repeat_rate_180d >= 0 && g.repeat_rate_180d <= 1);
    // an anchor before most of the history: fewer than 20 second purchases -> the 30-day default
    const early = (await admin(() => q1("SELECT app.second_purchase_gap($1, '2024-11-01') AS g", [A]))).g;
    assert.ok(early.second_purchases < 20, String(early.second_purchases));
    assert.deepEqual([early.days, early.source], [30, 'default']);
  }, 'app_worker');
});

test('a reminder goes once to a first-time buyer past the typical gap, with its evidence and positive expected profit', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    const r = await generate();
    const gap = r.second_purchase_gap.days;
    const rows = await ofType('second_purchase');
    assert.ok(rows.length > 0, 'the seed has first-time buyers past the gap');
    const rfm = new Map((await admin(async () => (await db.query(
      'SELECT customer_id, segment, lifetime_orders, recency_days, aov FROM public.customer_rfm($1::date) WHERE seller_id = $2', [SEED_ANCHOR, A])).rows))
      .map((x) => [x.customer_id, x]));
    for (const s of rows) {
      const c = rfm.get(s.customer_id);
      assert.equal(c.lifetime_orders, 1);
      assert.ok(c.recency_days >= gap && c.recency_days < 3 * gap, `${c.recency_days} vs ${gap}`);
      assert.ok(!['Churned', 'VIP'].includes(c.segment));
      assert.deepEqual([s.status, s.recommended_incentive, s.recommended_channel, s.reason_code], ['approved', 'none', 'sms', 'journey_second_purchase']);
      const m = s.reason_metadata_json;
      assert.deepEqual([m.journey.name, m.journey.step, m.journey.typical_gap.days], ['first_to_second_purchase', 1, gap]);
      assert.equal(m.uplift.objective, 'onboarding');
      const e = Math.round((Number(m.uplift.used_uplift_pp) / 100) * Number(m.aov) * Number(m.margin)) - Number(m.message_cost);
      assert.equal(Number(s.expected_net_profit), e);
      assert.ok(e > 0, 'GR-06: only with positive expected net profit');
      assert.ok(s.description.includes('بدون مشوق'));
    }
    // the same customer gets no cross-sell or winback that day: one message
    const ids = rows.map((s) => s.customer_id);
    const other = await admin(async () => (await db.query(`SELECT count(*)::int AS n FROM public.smart_suggestions
      WHERE seller_id = $1 AND customer_id = ANY ($2) AND suggestion_type IN ('cross_sell', 'winback', 'welcome')`, [A, ids])).rows[0].n);
    assert.equal(other, 0);

    // once sent (or held out), never again: the next days create no reminder for them
    await markExecuted('second_purchase');
    await generate('2026-10-02');
    await generate('2026-10-08');
    const again = (await ofType('second_purchase')).filter((s) => s.status !== 'executed' && ids.includes(s.customer_id));
    assert.equal(again.length, 0);
  }, 'app_worker');
});

test('the welcome goes once; VIP care waits 90 days after the last one', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    const welcomed = (await ofType('welcome')).map((s) => s.customer_id);
    const vips = (await ofType('vip_care')).map((s) => s.customer_id);
    assert.ok(vips.length > 0, 'the seed has VIP customers');
    for (const s of await ofType('welcome')) assert.equal(s.reason_metadata_json.journey.step, 0);
    for (const s of await ofType('vip_care')) assert.equal(s.reason_metadata_json.journey.cadence_days, 90);
    await markExecuted('welcome');
    await markExecuted('vip_care');
    await generate('2026-10-08');
    const open = (type, ids) => ofType(type).then((r) => r.filter((s) => s.status !== 'executed' && ids.includes(s.customer_id)));
    assert.equal((await open('welcome', welcomed)).length, 0, 'no second welcome');
    assert.equal((await open('vip_care', vips)).length, 0, 'no VIP care within 90 days');
    // 91 days later VIP care may come back
    await admin(() => db.query("UPDATE public.smart_suggestions SET executed_at = now() - interval '91 days' WHERE seller_id = $1 AND suggestion_type = 'vip_care'", [A]));
    await generate('2026-10-09');
    assert.ok((await open('vip_care', vips)).length > 0);
  }, 'app_worker');
});

test('not profitable -> an explicit no action, never a reminder', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await admin(() => db.query('UPDATE public.messaging_settings SET cost_per_message_sms = 90000000 WHERE seller_id = $1', [A]));
    await generate();
    assert.equal((await ofType('second_purchase')).length, 0);
    const na = (await ofType('no_action')).filter((s) => s.reason_metadata_json.journey?.step === 1);
    assert.ok(na.length > 0);
    assert.ok(na.every((s) => s.reason_code === 'expected_net_profit_not_positive' && s.status === 'cancelled'));
  }, 'app_worker');
});

test('execution: an onboarding campaign with the reminder text (no incentive, no deadline) and a control group', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    const n = (await ofType('second_purchase')).length;
    const r = await asRole(db, 'app_worker', async () =>
      (await q1('SELECT public.execute_suggestions($1::date, $2::timestamptz) AS r', [SEED_ANCHOR, DISPATCH_AT])).r, 'app_worker');
    assert.ok(r.campaigns_created > 0);
    const c = await admin(() => q1(`SELECT DISTINCT c.objective, c.message, c.incentive_type, c.control_group_pct, c.tone
      FROM public.campaigns c JOIN public.smart_suggestions s ON s.seller_id = c.seller_id AND s.campaign_id = c.id
      WHERE s.seller_id = $1 AND s.suggestion_type = 'second_purchase'`, [A]));
    assert.deepEqual([c.objective, c.incentive_type, c.control_group_pct, c.tone], ['onboarding', 'none', 20, 'welcoming']);
    assert.ok(c.message.includes('اولین خریدتان'));
    assert.doesNotMatch(c.message, /[0-9۰-۹]/, 'GR-05: no number, no deadline');
    assert.deepEqual(await admin(async () => (await q1('SELECT app.message_claims($1) AS r', [c.message])).r), []);
    assert.equal((await ofType('second_purchase')).filter((s) => s.campaign_id).length, n);
  }, 'app_worker');
});

test('journey report: per step sent / held out and purchase rates; each seller sees only its own', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    // two reminders: one treated buyer, one held-out non-buyer (as record_suggestion_outcomes leaves them)
    const [s1, s2] = await ofType('second_purchase');
    await admin(() => db.query(`UPDATE public.smart_suggestions SET status = 'executed', executed_at = $2::timestamptz,
      result_type = CASE WHEN id = $3 THEN 'purchase' ELSE 'held_out_control' END,
      result_metadata_json = CASE WHEN id = $3 THEN '{"group":"treatment","orders":1}' ELSE '{"group":"control","orders":0}' END::jsonb
      WHERE seller_id = $1 AND id IN ($3, $4)`, [A, DISPATCH_AT, s1.id, s2.id]));
    /** the dashboard's call: the authenticated role with a seller's claims, in this same transaction */
    const report = async (seller) => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
      return asRole(db, 'authenticated', async () => (await q1("SELECT public.second_purchase_journey('2026-10-09') AS j")).j, 'app_worker');
    };
    const j = await report(A);
    assert.equal(j.gap.source, 'median');
    const sp = j.steps.second_purchase;
    assert.deepEqual([sp.sent, sp.held_out, sp.treatment.bought, Number(sp.treatment.rate), sp.control.measured, Number(sp.control.rate)], [1, 1, 1, 1, 1, 0]);
    assert.equal(Number(sp.uplift_pp), 100);
    assert.equal((await report(B)).steps.second_purchase, undefined, 'B does not see A\'s reminders');
  }, 'app_worker');
});
