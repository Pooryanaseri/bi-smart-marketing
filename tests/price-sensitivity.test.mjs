// Migration 0029: Price Sensitivity Score (PDF §8). Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, ownerOf } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const ps = (customer) => q1('SELECT * FROM public.price_sensitivity($1::date) WHERE customer_id = $2', [SEED_ANCHOR, customer]);
const newCustomer = async () => (await q1("INSERT INTO public.customers (code, consent_sms, consent_email) VALUES ($1, true, true) RETURNING id",
  [`PS-${randomUUID().slice(0, 8)}`])).id;
const invoice = (customer, daysAgo, subtotal, discount, status = 'completed') => db.query(
  `INSERT INTO public.invoices (customer_id, order_number, status, subtotal, discount_amount, total_amount, net_profit, purchased_at)
   VALUES ($1, $2, $3, $4::numeric, $5::numeric, $4::numeric - $5::numeric, ($4::numeric - $5::numeric) * 0.3, $6::date - $7::integer)`,
  [customer, `PS-${randomUUID().slice(0, 8)}`, status, subtotal, discount, SEED_ANCHOR, daysAgo]);

test('the score is the explained weighted mean of its signals and matches an independent computation', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    await invoice(c, 40, 1_000_000, 100_000);      // 10% off
    await invoice(c, 30, 1_000_000, 0);
    await invoice(c, 20, 2_000_000, 400_000);      // 20% off
    await invoice(c, 10, 1_000_000, 0);
    const r = await ps(c);
    const max = Number((await q1('SELECT max_discount_pct m FROM public.messaging_settings')).m) / 100;
    const dRatio = 2 / 4, depth = (0.10 + 0.20) / 2;
    const expected = Math.round(1000 * (0.45 * dRatio + 0.35 * Math.min(1, depth / max)) / 0.80) / 10;
    assert.equal(Number(r.score), expected);
    assert.equal(Number(r.components.discount_ratio), 0.5);
    assert.equal(Number(r.components.full_price_ratio), 0.5);
    assert.equal(r.components.wallet_reaction, null, 'no credit received: the signal is absent, weights renormalised');
    assert.equal(r.components.bundle_reaction, null);
    assert.ok(r.evidence.unavailable.free_shipping_reaction, 'unrecorded signals say why');
  });
});

test('GR-08: cancelled or fraudulent discounted invoices do not make a customer look price sensitive', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    for (const d of [30, 20, 10]) await invoice(c, d, 1_000_000, 0);
    const before = Number((await ps(c)).score);
    for (const status of ['cancelled', 'fraudulent', 'invalid']) await invoice(c, 5, 1_000_000, 300_000, status);
    assert.equal(Number((await ps(c)).score), before);
    assert.equal(before, 0);
  });
});

test('bands, recommendations and the minimum history', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const hunter = await newCustomer();
    for (const d of [40, 30, 20, 10]) await invoice(hunter, d, 1_000_000, 300_000);   // always 30% off
    const h = await ps(hunter);
    assert.equal(h.band, 'high');
    assert.deepEqual(h.recommended_incentives, ['discount', 'wallet_credit', 'real_deadline']);
    const loyal = await newCustomer();
    for (const d of [40, 30, 20]) await invoice(loyal, d, 1_000_000, 0);
    const l = await ps(loyal);
    assert.deepEqual([Number(l.score), l.band], [0, 'low']);
    assert.ok(l.recommended_incentives.includes('vip_service'));
    const fresh = await newCustomer();
    await invoice(fresh, 5, 1_000_000, 300_000);
    const f = await ps(fresh);
    assert.deepEqual([f.score, f.band, f.evidence.reason], [null, 'unknown', 'insufficient_history']);
  });
});

test('wallet reaction: the share of received credit that was spent joins the score', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    for (const d of [40, 30, 20]) await invoice(c, d, 1_000_000, 0);
    // credit created "before" the analysis day (the function only counts credit received before it)
    await db.query('SELECT public.wallet_credit($1, 10000, $2, NULL, $3)', [c, 'آزمون', `test-${randomUUID()}`]);
    await db.query('SELECT public.wallet_debit($1, 5000, $2, NULL, $3)', [c, 'خرید', `test-${randomUUID()}`]);
    const r = (await db.query('SELECT * FROM public.price_sensitivity(current_date + 2) WHERE customer_id = $1', [c])).rows[0];
    assert.equal(Number(r.components.wallet_reaction), 0.5);
    assert.equal(Number(r.score), Math.round(1000 * (0.20 * 0.5) / 1.0) / 10);
  });
});

test('ladder: low sensitivity never gets credit or discount, medium never a discount (explicit no-action)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const rows = (await db.query(
      `SELECT r.customer_id, p.band FROM public.customer_rfm($1::date) r JOIN public.price_sensitivity($1::date) p USING (customer_id)
        JOIN public.customers c ON c.id = r.customer_id
        WHERE r.segment IN ('At Risk', 'Churned') AND c.consent_sms AND NOT c.archived_for_marketing`, [SEED_ANCHOR])).rows;
    const low = rows.find((x) => x.band === 'low');
    const medium = rows.find((x) => x.band === 'medium');
    assert.ok(low && medium, 'precondition: both bands among At Risk / Churned customers');
    const ladder = async (customer, failures) => {
      await asRole(db, 'none', async () => {
        await clearSuggestions(db);
        for (let i = 0; i < failures; i++) {
          await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
            reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status,
            idempotency_key, expires_at, executed_at, result_type)
            VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'low', 'sms', 'empathetic', $4, 'executed',
                    $3, now(), now() - interval '20 days', 'no_purchase')`, [A, customer, `old:${customer}:${i}`, i === 2 ? 'wallet_credit' : 'none']);
        }
      });
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
      await asRole(db, 'app_worker', () => db.query('SELECT public.generate_suggestions($1::date)', [SEED_ANCHOR]));
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
      return q1("SELECT suggestion_type, reason_code, recommended_incentive, reason_metadata_json FROM public.smart_suggestions WHERE customer_id = $1 AND status <> 'executed'", [customer]);
    };
    // 0143: where the next rung would be money, a low-sensitivity customer is routed to a value-add message instead
    // (still only when it is expected to pay), never to credit or discount
    const l2 = await ladder(low.customer_id, 2);
    assert.equal(l2.recommended_incentive, 'none');
    assert.equal(l2.reason_metadata_json.price_sensitivity.band, 'low');
    const cands = l2.reason_metadata_json.next_best_action.candidates;
    assert.deepEqual(cands.map((c) => [c.action, c.allowed]), [['none', true], ['wallet_credit', false], ['discount', false]]);
    assert.match(l2.reason_metadata_json.next_best_action.margin_guardrail, /price-insensitive/);
    if (l2.suggestion_type === 'no_action') assert.equal(l2.reason_code, 'expected_net_profit_not_positive');
    else assert.equal(l2.suggestion_type, 'winback');
    const l4 = await ladder(low.customer_id, 4);
    assert.deepEqual([l4.suggestion_type, l4.reason_code], ['no_action', 'escalation_exhausted'], 'the ladder still stops');
    const m3 = await ladder(medium.customer_id, 3);
    assert.deepEqual([m3.suggestion_type, m3.reason_code], ['no_action', 'price_sensitivity_medium']);
    const m2 = await ladder(medium.customer_id, 2);
    assert.notEqual(m2.reason_code, 'price_sensitivity_medium', 'a medium customer may still get the (profitable) wallet step');
  });
});

test('another seller sees no score of A', async () => {
  await asClaims(db, ownerOf(B), async () => {
    assert.equal((await q1('SELECT count(*)::int n FROM public.price_sensitivity($1::date) WHERE seller_id = $2', [SEED_ANCHOR, A])).n, 0);
  });
});
