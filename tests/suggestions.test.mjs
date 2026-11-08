// Migration 0020: Decision & Action Engine, smart suggestions (PDF §14, §10, §15).
// Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, clearSuggestions, client, expectSqlError, ignorePriceSensitivity, ownerOf, tenant, unprovenMessageUplift } from './helpers.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0b3', role: 'authenticated', seller_id: seller });
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const generate = (asOf = SEED_ANCHOR) => asRole(db, 'app_worker', async () =>
  (await q1('SELECT public.generate_suggestions($1::date) AS r', [asOf])).r, 'app_worker');
const all = () => asRole(db, 'none', async () =>
  (await db.query('SELECT * FROM public.smart_suggestions WHERE seller_id = $1', [A])).rows, 'app_worker');

/** Fresh slate inside the transaction: the dev DB may already hold suggestions from the nightly job. */
const clear = () => asRole(db, 'none', () => clearSuggestions(db), 'app_worker');

test('only the job generates; it is idempotent per (type, target, day)', async () => {
  for (const role of ['authenticated', 'anon']) {
    assert.equal((await q1("SELECT has_function_privilege($1, 'public.generate_suggestions(date)', 'EXECUTE') AS x", [role])).x, false);
  }
  await asClaims(db, JOB(A), async () => {
    await clear();
    const first = await generate();
    assert.ok(first.created > 0);
    assert.equal((await generate()).created, 0);
    const keys = (await all()).map((s) => s.idempotency_key);
    assert.equal(new Set(keys).size, keys.length);
  }, 'app_worker');
});

test('each segment maps to the prompt\'s action and tone; every row carries its evidence', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    const rows = await all();
    const segOf = new Map((await asRole(db, 'none', async () =>
      (await db.query('SELECT customer_id, segment, marketing_consent FROM public.customer_rfm($1::date) WHERE seller_id = $2', [SEED_ANCHOR, A])).rows,
    'app_worker')).map((r) => [r.customer_id, r]));
    const expect = { 'At Risk': ['winback', 'empathetic'], Churned: ['reactivation', 'empathetic'], VIP: ['vip_care', 'exclusive'], New: ['welcome', 'welcoming'], Opportunity: ['cross_sell', 'encouraging'] };
    // 0083: the second-purchase reminder follows the journey, not the segment (a first-time buyer in any segment but Churned / VIP)
    for (const s of rows.filter((x) => x.suggestion_type === 'second_purchase')) {
      const c = segOf.get(s.customer_id);
      assert.ok(!['Churned', 'VIP'].includes(c.segment), c.segment);
      assert.equal(s.recommended_tone, 'welcoming');
      const j = s.reason_metadata_json.journey;
      assert.deepEqual([j.step, j.lifetime_orders], [1, 1]);
      assert.ok(j.days_since_first_purchase >= j.typical_gap.days && j.days_since_first_purchase < 3 * j.typical_gap.days);
    }
    for (const s of rows.filter((x) => x.customer_id && !['no_action', 'second_purchase'].includes(x.suggestion_type))) {
      const c = segOf.get(s.customer_id);
      assert.equal(c.marketing_consent, true, 'only contactable customers get messages');
      assert.deepEqual([s.suggestion_type, s.recommended_tone], expect[c.segment], `${c.segment}`);
      assert.equal(s.reason_metadata_json.segment, c.segment);
      assert.ok(s.reason_code && s.description);
    }
    // VIP: service, never a discount (GR-06)
    assert.ok(rows.filter((s) => s.suggestion_type === 'vip_care').every((s) => s.recommended_incentive === 'none'));
    // the customers outside the PDF groups (Regular / Dormant, 0165) get nothing but the second-purchase nudge
    assert.ok(!rows.some((s) => s.customer_id && s.suggestion_type !== 'second_purchase' && ['Regular', 'Dormant'].includes(segOf.get(s.customer_id)?.segment)));
  }, 'app_worker');
});

test('expected net profit = uplift x AOV x margin - message cost; not positive -> explicit no action', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    for (const s of (await all()).filter((x) => x.suggestion_type === 'winback')) {
      const m = s.reason_metadata_json;
      const e = Math.round((Number(m.uplift.used_uplift_pp) / 100) * Number(m.aov) * Number(m.margin)) - Number(m.message_cost);
      assert.equal(Number(s.expected_net_profit), e);
      assert.ok(e > 0);
    }
    // make every message unprofitable: a huge message cost
    await clear();
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET cost_per_message_sms = 90000000 WHERE seller_id = $1', [A]), 'app_worker');
    await generate();
    const rows = await all();
    const msgTypes = rows.filter((s) => ['winback', 'reactivation', 'cross_sell'].includes(s.suggestion_type));
    assert.equal(msgTypes.length, 0);
    const none = rows.filter((s) => s.suggestion_type === 'no_action');
    assert.ok(none.length > 0);
    assert.ok(none.every((s) => s.reason_code === 'expected_net_profit_not_positive' && s.status === 'cancelled' && s.recommended_channel === 'none'));
  }, 'app_worker');
});

test('cross-sell only suggests an in-stock product the customer has not bought, from an active rule', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    // the test must not depend on which day the nightly basket job last ran
    await asRole(db, 'app_worker', () => db.query('SELECT public.refresh_product_affinity_rules($1::date)', [SEED_ANCHOR]), 'app_worker');
    await generate();
    const xs = (await all()).filter((s) => s.suggestion_type === 'cross_sell');
    assert.ok(xs.length > 0);
    for (const s of xs) {
      const bought = await asRole(db, 'none', async () => (await q1(`SELECT count(*)::int n FROM public.invoices i JOIN public.invoice_items it ON it.invoice_id = i.id
        WHERE i.customer_id = $1 AND it.product_id = $2 AND i.status = 'completed'`, [s.customer_id, s.product_id])).n, 'app_worker');
      assert.equal(bought, 0);
      assert.ok(Number(s.reason_metadata_json.on_hand) > 0);
      assert.equal(s.reason_metadata_json.rule.consequent_product_id, s.product_id);
    }
  }, 'app_worker');
});

test('escalation ladder: failures move to wallet credit (needs approval), then discount, then stop', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await asRole(db, 'none', () => unprovenMessageUplift(db, A), 'app_worker');
    await generate();
    const wb = (await all()).find((s) => s.suggestion_type === 'winback');
    const cust = wb.customer_id;
    // past failures as the ladder made them: messages first, then the wallet credit, then the discount (0081: an action that
    // failed for the customer is not offered again); `as` overrides the incentives recorded
    const fail = async (n, as = ['none', 'none', 'wallet_credit', 'discount']) => {
      await clear();
      await asRole(db, 'none', async () => {
        for (let i = 0; i < n; i++) {
          await db.query(`INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
            reason_metadata_json, confidence_score, risk_level, recommended_channel, recommended_tone, recommended_incentive, status,
            idempotency_key, expires_at, executed_at, result_type)
            VALUES ($1, $2, 'customer', 'winback', 't', 'd', 'segment_at_risk', '{}', 0.5, 'low', 'sms', 'empathetic', $4, 'executed',
                    $3, now(), now() - interval '20 days', 'no_purchase')`, [A, cust, `old:${i}`, as[i]]);
        }
      }, 'app_worker');
      await generate();
      return (await all()).find((s) => s.customer_id === cust && s.status !== 'executed');
    };
    // this test is about GR-06 pricing: sensitivity unknown for everyone, so it does not take part (0029)
    await asRole(db, 'none', () => ignorePriceSensitivity(db, A), 'app_worker');
    // ... and about the formula, so p0 is the rule here (the model's p0, migration 0037, is tested below)
    await asRole(db, 'none', () => db.query("DELETE FROM public.ml_predictions WHERE seller_id = $1 AND model_key = 'next_purchase_30d'", [A]), 'app_worker');
    // a small credit (1% of AOV -> the 10,000 minimum tier) so step 2 is profitable for this customer
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET wallet_credit_pct_of_aov = 1 WHERE seller_id = $1', [A]), 'app_worker');
    let s = await fail(2);
    assert.deepEqual([s.ladder_step, s.recommended_incentive, s.risk_level, s.status], [2, 'wallet_credit', 'medium', 'pending_approval']);
    const w = s.reason_metadata_json.wallet;
    const aov = Number(s.reason_metadata_json.aov), m = Number(s.reason_metadata_json.margin);
    // tier: the largest of 10k/20k/50k/100k/200k/500k not above 1% of AOV, at least 10k
    const tier = Math.max(10_000, ...[10_000, 20_000, 50_000, 100_000, 200_000, 500_000].filter((t) => t <= aov * 0.01));
    assert.equal(Number(w.credit_amount), tier);
    // Δ = p1·AOV·m − p1·credit − p0·AOV·m − message cost (organic buyers spend the credit too)
    const p0 = Number(w.organic_purchase_probability), p1 = Number(w.purchase_probability_with_credit);
    const expected = p1 * aov * m - p1 * tier - p0 * aov * m - Number(s.reason_metadata_json.message_cost);
    assert.ok(Math.abs(Number(s.expected_net_profit) - expected) <= 1 + aov * 0.001, `${s.expected_net_profit} vs ${expected}`);
    assert.ok(Number(s.expected_net_profit) > 0);
    // a credit larger than what it can earn is never proposed (GR-06)
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET wallet_credit_pct_of_aov = 30, wallet_credit_max = 500000 WHERE seller_id = $1', [A]), 'app_worker');
    const big = await fail(2);
    assert.deepEqual([big.suggestion_type, big.reason_code, big.status], ['no_action', 'expected_net_profit_not_positive', 'cancelled']);
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET wallet_credit_pct_of_aov = 1 WHERE seller_id = $1', [A]), 'app_worker');
    // step 3: a small discount (2%) so it can pay for itself; organic buyers take it too
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET targeted_discount_pct = 2 WHERE seller_id = $1', [A]), 'app_worker');
    s = await fail(3);
    assert.deepEqual([s.ladder_step, s.recommended_incentive, s.risk_level, s.status], [3, 'discount', 'high', 'pending_approval']);
    {
      const dm = s.reason_metadata_json.discount, md = s.reason_metadata_json;
      const aov = Number(md.aov), m = Number(md.margin), p0 = Number(dm.organic_purchase_probability), p1 = Number(dm.purchase_probability_with_discount);
      assert.equal(Number(dm.discount_pct), 2);
      const expected = p1 * aov * (m - 0.02) - p0 * aov * m - Number(md.message_cost);
      assert.ok(Math.abs(Number(s.expected_net_profit) - expected) <= 1 + aov * 0.001, `${s.expected_net_profit} vs ${expected}`);
    }
    // 0081 next best action: three failed messages, no credit tried yet: at step 3 both a credit and a discount are open and
    // the one with the larger expected Δ net profit wins (a 10k credit beats a 2% discount when AOV is above 500k)
    {
      const nba = await fail(3, ['none', 'none', 'none']);
      const md = nba.reason_metadata_json, c = md.next_best_action.candidates;
      const wal = c.find((x) => x.action === 'wallet_credit'), dis = c.find((x) => x.action === 'discount');
      assert.deepEqual([wal.allowed, dis.allowed, c.find((x) => x.action === 'none').allowed], [true, true, false]);
      const best = Number(wal.expected_net_profit) >= Number(dis.expected_net_profit) ? 'wallet_credit' : 'discount';
      assert.equal(md.next_best_action.chosen, best);
      assert.equal(nba.recommended_incentive, best);
      assert.equal(Number(nba.expected_net_profit), Number((best === 'wallet_credit' ? wal : dis).expected_net_profit));
      assert.ok(best === 'wallet_credit' ? md.wallet?.credit_amount : md.discount?.discount_pct, 'the chosen action carries what execution needs');
    }
    // a 30% discount gives away more than it brings in: explicit no action (GR-06)
    await asRole(db, 'none', () => db.query('UPDATE public.messaging_settings SET targeted_discount_pct = 30 WHERE seller_id = $1', [A]), 'app_worker');
    const big3 = await fail(3);
    assert.deepEqual([big3.suggestion_type, big3.reason_code], ['no_action', 'expected_net_profit_not_positive']);
    s = await fail(4);
    assert.deepEqual([s.suggestion_type, s.reason_code, s.status], ['no_action', 'escalation_exhausted', 'cancelled']);
  }, 'app_worker');
});

test('GR-06 p0 comes from the next-purchase model when it scored the customer this week, else from the rule (0037)', async () => {
  await asClaims(db, JOB(A), async () => {
    const c = (await asRole(db, 'none', () => q1("SELECT customer_id, ipi_days FROM public.customer_rfm($1::date) WHERE seller_id = $2 AND ipi_days > 0 LIMIT 1", [SEED_ANCHOR, A]), 'app_worker'));
    const p0 = (asOf) => asRole(db, 'none', () => q1('SELECT * FROM app.organic_p0($1, $2, $3::date, 7, $4)', [A, c.customer_id, asOf, c.ipi_days]), 'app_worker');
    await asRole(db, 'none', async () => {
      await db.query("DELETE FROM public.ml_predictions WHERE seller_id = $1 AND model_key = 'next_purchase_30d' AND customer_id = $2", [A, c.customer_id]);
      await db.query(`INSERT INTO public.ml_predictions (seller_id, model_key, model_version, source, customer_id, as_of, horizon_days, probability, explanation)
        VALUES ($1, 'next_purchase_30d', 'test-v', 'model', $2, $3::date - 2, 30, 0.6, '{}')`, [A, c.customer_id, SEED_ANCHOR]);
    }, 'app_worker');
    const m = await p0(SEED_ANCHOR);
    assert.equal(m.source, 'model:test-v');
    assert.ok(Math.abs(Number(m.p0) - (1 - 0.4 ** (7 / 30))) < 1e-6, 'the 30-day probability at a constant rate over 7 days');
    // a stale score (more than 7 days old) or a rule-fallback score is not used
    const stale = await p0('2026-10-20');
    assert.equal(stale.source, 'rule');
    assert.ok(Math.abs(Number(stale.p0) - Math.min(1, 7 / Number(c.ipi_days))) < 1e-6);
    await asRole(db, 'none', () => db.query("UPDATE public.ml_predictions SET source = 'rule_fallback' WHERE model_version = 'test-v'"), 'app_worker');
    assert.equal((await p0(SEED_ANCHOR)).source, 'rule');
  }, 'app_worker');
});

test('cross-sell only from rules that are not chance and whose add-on is available (0037)', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    const xs = (await all()).filter((s) => s.suggestion_type === 'cross_sell');
    const rec = await asRole(db, 'none', async () => {
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
      await db.query('SET LOCAL ROLE authenticated');
      const r = (await db.query('SELECT antecedent_product_id a, consequent_product_id c FROM public.basket_rule_significance($1::date) WHERE recommendable', [SEED_ANCHOR])).rows;
      await db.query('RESET ROLE');
      await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
      return r;
    }, 'app_worker');
    const ok = new Set(rec.map((r) => `${r.a}|${r.c}`));
    for (const s of xs) {
      const r = s.reason_metadata_json.rule;
      assert.ok(ok.has(`${r.antecedent_product_id}|${r.consequent_product_id}`), 'a significant, recommendable rule');
      assert.ok(Number(r.q_value) <= 0.05 && Number(r.lift_95[0]) > 1, JSON.stringify(r));
    }
  }, 'app_worker');
});

test('inventory engine raises dashboard alerts, never customer messages', async () => {
  await asClaims(db, JOB(A), async () => {
    await clear();
    await generate();
    const inv = (await all()).filter((s) => s.engine === 'inventory');
    assert.ok(inv.some((s) => s.suggestion_type === 'dead_stock_clearance'));
    assert.ok(inv.every((s) => s.recommended_channel === 'dashboard' && s.customer_id === null));
    assert.ok(inv.filter((s) => s.suggestion_type === 'dead_stock_clearance').every((s) => s.status === 'pending_approval'));
  }, 'app_worker');
});

test('only the owner decides; a rejection needs a reason; decisions are audited', async () => {
  await db.query('BEGIN');
  try {
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(A))]);
    await db.query('SET LOCAL ROLE app_worker');
    await db.query('SET LOCAL ROLE NONE'); await clearSuggestions(db); await db.query('SET LOCAL ROLE app_worker');
    await db.query("SELECT public.generate_suggestions($1::date)", [SEED_ANCHOR]);
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(tenant(A))]);
    const pending = await q1("SELECT id FROM public.smart_suggestions WHERE status = 'pending_approval' LIMIT 1");
    await expectSqlError(db, 'SELECT public.decide_suggestion($1, true)', [pending.id], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    await expectSqlError(db, "SELECT public.decide_suggestion($1, false, ' ')", [pending.id], '22023');
    const r = (await q1("SELECT public.decide_suggestion($1, false, 'باندل را خودم می‌چینم') AS r", [pending.id])).r;
    assert.deepEqual(r, { decided: true, status: 'rejected' });
    const again = (await q1('SELECT public.decide_suggestion($1, true) AS r', [pending.id])).r;
    assert.equal(again.reason, 'not_pending');
    const audit = await q1("SELECT action, after FROM public.audit_log WHERE entity = 'suggestion' AND entity_id = $1 ORDER BY seq DESC LIMIT 1", [pending.id]);
    assert.equal(audit.after.status, 'rejected');
    // tenants cannot write suggestions directly
    await expectSqlError(db, "UPDATE public.smart_suggestions SET status = 'approved'", [], '42501');
  } finally {
    await db.query('ROLLBACK');
  }
});

test('another seller never sees A\'s suggestions', async () => {
  await asClaims(db, JOB(A), async () => {
    await generate();
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    await db.query('SET LOCAL ROLE authenticated');
    assert.equal((await q1('SELECT count(*)::int n FROM public.smart_suggestions WHERE seller_id = $1', [A])).n, 0);
  }, 'app_worker');
});
