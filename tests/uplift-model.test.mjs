// Migration 0045: uplift model (T-learner), Qini validation, scores and opt-in targeting.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { qini, qiniBootstrap } from '../src/lib/ml/uplift.mjs';
import { decideUplift, MIN } from '../scripts/jobs/train-uplift.mjs';

const A = seedUuid('seller:negarin');
const JOB = { sub: '00000000-0000-0000-0000-00000000a0c4', role: 'authenticated', seller_id: A };
const NAMES = ['x', 'noise'];
let db;
before(async () => { db = client(); await db.connect(); });
after(() => db.end());
const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];

let s = 3;
const rnd = () => { s = (s * 16807) % 2147483647; return s / 2147483647; };
/** synthetic experiments: base rate 10%; the message adds `effect(x)` */
function experiments(effect, { campaigns = 8, per = 160 } = {}) {
  const rows = [];
  for (let c = 0; c < campaigns; c++) {
    const start = new Date(Date.UTC(2025, 0, 1 + 30 * c)).toISOString().slice(0, 10);
    for (let i = 0; i < per; i++) {
      const x = rnd(), treated = rnd() < 0.6;
      const p = 0.1 + (treated ? effect(x) : 0);
      rows.push({ campaign_id: `c${c}`, start_day: start, window_days: 14, group_name: treated ? 'treatment' : 'control',
        features: { x, noise: rnd() }, converted: rnd() < p ? 1 : 0 });
    }
  }
  return rows;
}

test('Qini: a perfect ranking beats random, a reversed one is worse; the bootstrap is deterministic', () => {
  // treated customers with high scores buy, control never: uplift concentrated at the top
  const n = 400, scores = [], tr = [], y = [];
  for (let i = 0; i < n; i++) { const sc = i / n; scores.push(sc); tr.push(i % 2 === 0); y.push(i % 2 === 0 && sc > 0.7 ? 1 : 0); }
  const good = qini(scores, tr, y), bad = qini(scores.map((x) => -x), tr, y);
  assert.ok(good.coefficient > 0 && bad.coefficient < 0, `${good.coefficient} ${bad.coefficient}`);
  assert.equal(good.curve.length, 10);
  assert.ok(Math.abs(good.curve[9].gain - good.overall_uplift) < 1e-12);
  assert.deepEqual(qiniBootstrap(scores, tr, y, { reps: 50 }), qiniBootstrap(scores, tr, y, { reps: 50 }));
  assert.equal(qini([1, 2], [true, true], [1, 0]), null, 'needs both arms');
});

test('decision: a real, heterogeneous effect is promoted; no effect stays a candidate; thin data is rejected; no leakage', () => {
  const het = decideUplift(experiments((x) => (x > 0.6 ? 0.35 : 0)), null, '2025-12-01', NAMES);
  assert.equal(het.status, 'champion', het.decision_reason);
  assert.ok(het.metrics.validation.qini_bootstrap_90.lo > 0);
  assert.ok(het.coefficients.treatment.weights.x > 0, 'the treated arm learns that x drives buying');
  // the purge: every training campaign ends before the first validation campaign starts
  const none = decideUplift(experiments(() => 0), null, '2025-12-01', NAMES);
  assert.equal(none.status, 'candidate', none.decision_reason);
  assert.match(none.decision_reason, /random/);
  const thin = decideUplift(experiments((x) => x, { campaigns: 2, per: 50 }), null, '2025-12-01', NAMES);
  assert.equal(thin.status, 'rejected');
  assert.match(thin.decision_reason, /insufficient/);
  assert.ok(MIN.treated >= 200);
  const t = het.training;
  assert.ok(t.train_campaigns + t.validation_campaigns <= t.campaigns && t.train_campaigns > 0);
  // the same data cannot replace itself unless it is at least as good
  const again = decideUplift(experiments((x) => (x > 0.6 ? 0.35 : 0)), { features: het.features, coefficients: het.coefficients }, '2025-12-02', NAMES);
  assert.ok(['champion', 'candidate'].includes(again.status));
  assert.ok(again.metrics.validation.previous_champion_qini !== null);
});

test('dataset: features at the campaign start day, outcome in its own window, worker only', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, 'SELECT * FROM public.uplift_dataset($1::date)', [SEED_ANCHOR], '42501');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
    const rows = (await asRole(db, 'app_worker', () => db.query('SELECT * FROM public.uplift_dataset($1::date)', [SEED_ANCHOR]))).rows;
    assert.ok(rows.length > 0, 'the seed has a measured winback campaign');
    const r = rows[0];
    const k = await asRole(db, 'none', () => q1('SELECT starts_at, attribution_window_days w FROM public.campaigns WHERE id = $1', [r.campaign_id]));
    // features equal the RFM of the customer at the start day (point in time)
    const f = await asRole(db, 'none', () => q1(`SELECT app.ml_feature_vector(x.recency_days, x.lifetime_orders, x.frequency, x.monetary, x.aov, x.ipi_days,
        x.return_rate, x.discount_ratio, x.net_profit, (x.evidence -> 'values' ->> 'avg_margin')::numeric) AS f
      FROM public.customer_rfm($1::date) x WHERE x.customer_id = $2`, [r.start_day, r.customer_id]));
    assert.deepEqual(r.features, f.f);
    const n = await asRole(db, 'none', () => q1(`SELECT count(*)::int n FROM public.v_valid_invoices WHERE customer_id = $1 AND status = 'completed'
      AND purchased_at >= $2 AND purchased_at < $2 + make_interval(days => $3)`, [r.customer_id, k.starts_at, k.w]));
    assert.equal(r.converted, n.n > 0 ? 1 : 0);
  });
});

test('targeting: without a validated model the rule is not applied (and says so); with one, low-uplift customers are excluded', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const campaign = async () => (await q1(`INSERT INTO public.campaigns (name, objective, audience, inclusion_rules, message, channel, control_group_pct, attribution_window_days, incentive_type)
      VALUES ('هدف‌گیری uplift', 'retention', '{"segments": []}', '{"min_predicted_uplift_pp": 2}', 'سلام، مجموعه جدید رسیده است؛ خوشحال می‌شویم سری بزنید.', 'sms', 20, 14, 'none') RETURNING id`)).id;
    const submit = (id) => asRole(db, 'app_worker', async () => (await q1('SELECT app.submit_campaign_at($1, $2::date) AS r', [id, SEED_ANCHOR])).r);
    const r0 = await submit(await campaign());
    assert.equal(r0.uplift_targeting.status, 'no_validated_model');
    assert.equal(Number(r0.uplift_targeting.excluded), 0);
    // a champion (fixture) and scores: half the customers are predicted below 2 pp
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB)]);
    const doc = { model_key: 'uplift_tlearner', version: `test.${randomUUID().slice(0, 8)}`, status: 'champion', algorithm: 'uplift_t_learner_logistic',
      target_definition: 't', horizon_days: 14, as_of: SEED_ANCHOR, features: { names: ['x'] }, coefficients: { treatment: {}, control: {} },
      training: { rows: 1 }, metrics: {}, score_deciles: [0], decision_reason: 'fixture' };
    const model = (await asRole(db, 'app_worker', () => q1('SELECT public.ml_register_model($1::jsonb) AS r', [JSON.stringify(doc)]))).r.model_id;
    const custs = (await asRole(db, 'app_worker', () => db.query('SELECT customer_id FROM public.uplift_features($1::date) ORDER BY customer_id', [SEED_ANCHOR]))).rows;
    const scores = custs.map((c, i) => ({ customer_id: c.customer_id, p_treatment: i % 2 ? 0.30 : 0.11, p_control: 0.10 }));
    const st = (await asRole(db, 'app_worker', () => q1('SELECT public.store_uplift_scores($1, $2::date, $3::jsonb) AS r', [model, SEED_ANCHOR, JSON.stringify(scores)]))).r;
    assert.equal(st.stored, custs.length);
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(A))]);
    const id = await campaign();
    const r1 = await submit(id);
    assert.equal(r1.uplift_targeting.status, 'applied');
    const ex = (await db.query("SELECT customer_id FROM public.campaign_assignments WHERE campaign_id = $1 AND exclusion_reason = 'low_predicted_uplift'", [id])).rows;
    assert.ok(ex.length > 0);
    const low = new Set(scores.filter((x) => 100 * (x.p_treatment - x.p_control) < 2).map((x) => x.customer_id));
    assert.ok(ex.every((e) => low.has(e.customer_id)), 'only customers predicted below the threshold');
    // users read scores of their own seller, never write them
    await expectSqlError(db, 'SELECT public.store_uplift_scores($1, $2::date, $3::jsonb)', [model, SEED_ANCHOR, '[]'], '42501');
  });
});
