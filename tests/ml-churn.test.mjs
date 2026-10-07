// Migration 0032: model registry + churn logistic regression (PDF §21). Rolled-back transactions on the dev database.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { predict } from '../src/lib/ml/logreg.mjs';
import { MIN_TRAIN_ROWS, trainAndDecide } from '../scripts/jobs/train-churn.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0ba', role: 'authenticated', seller_id: seller });
const FEATURES = ['log_recency', 'log_orders', 'log_frequency', 'log_monetary', 'log_aov', 'single_purchase',
  'recency_over_ipi', 'return_rate', 'discount_ratio'];
const FUNCS = ['public.ml_churn_dataset(date,integer,integer)', 'public.ml_register_model(jsonb)', 'public.ml_champion(text)',
  'public.ml_score_churn(date)', 'public.ml_evaluate_churn(date)'];
let db;

before(async () => { db = client(); await db.connect(); });
after(() => db.end());

const q1 = async (sql, params) => (await db.query(sql, params)).rows[0];
const asWorker = async (seller, fn) => {
  await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(JOB(seller))]);
  await db.query('SET LOCAL ROLE app_worker');
  try { return await fn(); } finally {
    await db.query('SET LOCAL ROLE authenticated');
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(seller))]);
  }
};
/** a known model document (weights chosen by hand: recency raises churn, orders lower it) */
const doc = (version, status, extra = {}) => ({
  model_key: 'churn_logreg', version, status, algorithm: 'logistic_regression_l2', horizon_days: 90, as_of: SEED_ANCHOR,
  target_definition: 'test', training: { rows: 0 }, metrics: { validation: { model: { auc: 0.8 } } }, decision_reason: `test ${status}`,
  features: { names: FEATURES, mean: Object.fromEntries(FEATURES.map((f) => [f, 0.5])), std: Object.fromEntries(FEATURES.map((f) => [f, 1])) },
  coefficients: { intercept: -0.4, weights: Object.fromEntries(FEATURES.map((f, i) => [f, f === 'log_recency' ? 0.9 : f === 'log_orders' ? -0.6 : 0.05 * i])) },
  score_deciles: [0.1, 0.2, 0.3, 0.4, 0.5, 0.6, 0.7, 0.8, 0.9],
  ...extra,
});
/** retire whatever champion the dev database has, so each test controls the registry */
const clearChampion = (seller) => asRole(db, 'none', () => db.query(
  "UPDATE public.ml_models SET status = 'retired', retired_at = now() WHERE seller_id = $1 AND status = 'champion'", [seller]));
const invoice = (customer, day, status = 'completed') => db.query(
  `INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
   VALUES ($1, $2, $3, 1000000, 1000000, 300000, $4::date + time '12:00')`, [customer, `ML-${randomUUID().slice(0, 8)}`, status, day]);
const newCustomer = async () => (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`ML-${randomUUID().slice(0, 8)}`])).id;

// monthly cutoffs for synthetic trainer data (14 months: enough to purge a 180-day label horizon)
const monthly = (c) => new Date(Date.UTC(2025, 7 + c, 1)).toISOString().slice(0, 10);

test('only the worker trains, registers, scores and evaluates; users read, never write', async () => {
  for (const role of ['authenticated', 'anon']) {
    for (const f of FUNCS) assert.equal((await q1("SELECT has_function_privilege($1, $2, 'EXECUTE') AS x", [role, f])).x, false, `${role} ${f}`);
  }
  await asClaims(db, ownerOf(A), async () => {
    await expectSqlError(db, "INSERT INTO public.ml_models (model_key, version, status, algorithm, target_definition, horizon_days, features, training, metrics, decision_reason) VALUES ('churn_logreg', 'x1', 'candidate', 'x', 'x', 90, '{}', '{}', '{}', 'x')", [], '42501');
    await expectSqlError(db, 'UPDATE public.ml_predictions SET probability = 0', [], '42501');
    await expectSqlError(db, 'DELETE FROM public.ml_runs', [], '42501');
  });
});

test('dataset: point-in-time features and labels from valid invoices only (GR-08)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const cancelledAfter = await newCustomer();
    await invoice(cancelledAfter, '2026-06-01');
    await invoice(cancelledAfter, '2026-07-20', 'cancelled');   // not a purchase: still churned
    await invoice(cancelledAfter, '2026-07-25', 'fraudulent');
    const cameBack = await newCustomer();
    await invoice(cameBack, '2026-06-01');
    await invoice(cameBack, '2026-07-20');                      // a real return inside the horizon
    const rows = await asWorker(A, async () => (await db.query(
      'SELECT cutoff::text, customer_id, features, churned FROM public.ml_churn_dataset($1::date, 90, 12) WHERE customer_id = ANY($2)',
      [SEED_ANCHOR, [cancelledAfter, cameBack]])).rows);
    const at = (c) => rows.find((r) => r.customer_id === c && r.cutoff === '2026-07-03');
    assert.equal(at(cancelledAfter).churned, 1);
    assert.equal(at(cameBack).churned, 0);
    // the later purchase is not visible to the features of the earlier cutoff (no leakage)
    assert.equal(at(cameBack).features.single_purchase, 1);
    assert.equal(Number(at(cameBack).features.log_orders), Number(Math.log(2).toFixed(6)));
    assert.equal(Number(at(cameBack).features.log_recency), Number(Math.log(1 + 31).toFixed(6)), 'whole days from the purchase to the start of the cutoff day (Tehran)');
    // a cutoff before the first purchase has no row; the last cutoff leaves a full horizon before as_of
    assert.ok(!rows.some((r) => r.cutoff < '2026-06-01'));
    assert.ok(rows.every((r) => r.cutoff <= '2026-07-03'));
    await asWorker(A, () => expectSqlError(db, 'SELECT * FROM public.ml_churn_dataset($1::date, 3, 12)', [SEED_ANCHOR], '22023'));
  });
});

test('registry: one champion, a challenger only replaces it when promoted, versions are idempotent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A);
    await asWorker(A, async () => {
      const reg = async (d) => (await q1('SELECT public.ml_register_model($1::jsonb) AS r', [JSON.stringify(d)])).r;
      const v1 = await reg(doc('t-v1', 'champion'));
      const v2 = await reg(doc('t-v2', 'candidate'));
      assert.equal((await q1("SELECT public.ml_champion('churn_logreg') AS c")).c.version, 't-v1', 'a candidate does not take over');
      const again = await reg(doc('t-v1', 'champion'));
      assert.deepEqual([again.duplicate, again.model_id], [true, v1.model_id]);
      await reg(doc('t-v3', 'champion'));
      assert.equal((await q1("SELECT public.ml_champion('churn_logreg') AS c")).c.version, 't-v3');
      assert.ok(v2.model_id);
      await expectSqlError(db, 'SELECT public.ml_register_model($1::jsonb)', [JSON.stringify(doc('t-v4', 'retired'))], '22023');
      await expectSqlError(db, 'SELECT public.ml_register_model($1::jsonb)', [JSON.stringify(doc('t-v5', 'champion', { coefficients: null }))], '23514');
    });
    const st = (await db.query("SELECT version, status FROM public.ml_models WHERE version LIKE 't-v%' ORDER BY version")).rows;
    assert.deepEqual(st.map((x) => `${x.version}:${x.status}`), ['t-v1:retired', 't-v2:candidate', 't-v3:champion']);
    assert.equal((await q1("SELECT count(*)::int n FROM public.ml_runs WHERE run_type = 'train' AND model_id IN (SELECT id FROM public.ml_models WHERE version LIKE 't-v%')")).n, 3);
    assert.equal((await q1("SELECT count(*)::int n FROM public.audit_log WHERE entity = 'ml_model' AND after ->> 'version' = 't-v3'")).n >= 1, true, 'the registry is audited');
  });
});

test('scoring: SQL equals the JS model, explains the top contributions, is idempotent, and measures drift', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A);
    const day = '2026-09-15';
    const d = doc('t-score', 'champion');
    const r = await asWorker(A, async () => {
      await db.query('SELECT public.ml_register_model($1::jsonb)', [JSON.stringify(d)]);
      const first = (await q1('SELECT public.ml_score_churn($1::date) AS r', [day])).r;
      const second = (await q1('SELECT public.ml_score_churn($1::date) AS r', [day])).r;
      return { first, second };
    });
    assert.equal(r.first.source, 'model');
    assert.ok(r.first.scored > 0);
    assert.equal(r.second.scored, 0, 'a re-run on the same day stores nothing new');
    assert.ok(Number(r.first.psi) >= 0);
    assert.equal(r.first.drift, Number(r.first.psi) >= 0.2);
    const rows = await asRole(db, 'none', async () => (await db.query(
      `SELECT p.customer_id, p.probability, p.explanation, app.churn_feature_vector(x.recency_days, x.lifetime_orders, x.frequency, x.monetary,
              x.aov, x.ipi_days, x.return_rate, x.discount_ratio) AS f
         FROM public.ml_predictions p JOIN public.customer_rfm($2::date) x ON x.seller_id = p.seller_id AND x.customer_id = p.customer_id
        WHERE p.seller_id = $1 AND p.as_of = $2::date AND p.model_version = 't-score'`, [A, day])).rows);
    assert.equal(rows.length, r.first.scored);
    const m = { names: FEATURES, mean: d.features.mean, std: d.features.std, intercept: d.coefficients.intercept, weights: d.coefficients.weights };
    for (const row of rows) {
      assert.ok(Math.abs(Number(row.probability) - predict(m, row.f)) < 1e-5, `customer ${row.customer_id}`);
      const top = row.explanation.top_contributions;
      assert.equal(top.length, 3);
      assert.ok(Math.abs(top[0].contribution) >= Math.abs(top[2].contribution));
      assert.equal(row.explanation.model_version, 't-score');
    }
    const run = await q1("SELECT duration_ms, psi, rows FROM public.ml_runs WHERE run_type = 'score' AND as_of = $1::date ORDER BY created_at DESC LIMIT 1", [day]);
    assert.ok(run.duration_ms >= 0 && run.psi !== null);
  });
});

test('fallback: without a champion the rule scores, and says so', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A);
    const day = '2026-09-16';
    const r = await asWorker(A, async () => (await q1('SELECT public.ml_score_churn($1::date) AS r', [day])).r);
    assert.deepEqual([r.source, r.psi, r.drift], ['rule_fallback', null, false]);
    const mismatched = await q1(`SELECT count(*)::int n FROM public.ml_predictions p
      JOIN public.customer_rfm($1::date) x ON x.customer_id = p.customer_id
      WHERE p.as_of = $1::date AND (p.source <> 'rule_fallback' OR p.probability <> round(least(1, greatest(0, coalesce(x.churn_probability, 0))), 5))`, [day]);
    assert.equal(mismatched.n, 0);
    const one = await q1('SELECT explanation FROM public.ml_predictions WHERE as_of = $1::date LIMIT 1', [day]);
    assert.ok(one.explanation.reason && one.explanation.rule);
  });
});

test('evaluate: predictions a full horizon old are checked against what happened; the KPIs report it', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A);
    const past = '2026-06-01';
    const r = await asWorker(A, async () => {
      await db.query('SELECT public.ml_score_churn($1::date)', [past]);
      return (await q1('SELECT public.ml_evaluate_churn($1::date) AS r', [SEED_ANCHOR])).r;
    });
    assert.equal(r.predicted_on, past);
    // independent computation of the label and the error
    const exp = await q1(`SELECT count(*)::int n, round(avg(abs(p.probability - y)), 4) mae FROM (
        SELECT p.probability, CASE WHEN EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.customer_id = p.customer_id AND i.status = 'completed'
               AND i.purchased_at >= app.day_start($1::date) AND i.purchased_at < app.day_start($1::date + 90)) THEN 0 ELSE 1 END AS y
          FROM public.ml_predictions p WHERE p.as_of = $1::date AND p.model_key = 'churn_logreg') p`, [past]);
    assert.equal(r.evaluated, exp.n);
    assert.equal(Number(r.mae), Number(exp.mae));
    const k = (await q1('SELECT public.kpi_summary($1::date, 30) AS k', [SEED_ANCHOR])).k;
    assert.equal(k.inventory.forecast_error.available, true);
    assert.equal(Number(k.inventory.forecast_error.value), Number(exp.mae));
    assert.equal(k.operational.model_latency.available, true);
    assert.equal(k.operational.model_latency.unit, 'ms');
    assert.equal(k.operational.model_drift.available, false, 'the latest run was the rule: no baseline for drift');
  });
  // the trainer refuses to learn from too little data; the rule stays
  const tiny = Array.from({ length: 50 }, (_, i) => ({ cutoff: `2026-0${1 + (i % 3)}-01`, churned: i % 2,
    rule_probability: 0.5, features: Object.fromEntries(FEATURES.map((f) => [f, i % 7])) }));
  const d = trainAndDecide(tiny, null, SEED_ANCHOR);
  assert.equal(d.status, 'rejected');
  assert.match(d.decision_reason, /insufficient data/);
  assert.ok(MIN_TRAIN_ROWS > 50);
});

test('trainer: a model that beats the rule is promoted; one that does not beat the champion stays a candidate', () => {
  // deterministic synthetic data: churn follows log_recency, the rule is uninformative
  let s = 7;
  const rnd = () => { s = (s * 16807) % 2147483647; return s / 2147483647; };
  const rows = [];
  for (let c = 0; c < 14; c++) {
    for (let i = 0; i < 60; i++) {
      const x = rnd() * 5;
      rows.push({ cutoff: monthly(c), churned: rnd() < 1 / (1 + Math.exp(-(x - 2.5) * 2)) ? 1 : 0, rule_probability: 0.5,
        features: Object.fromEntries(FEATURES.map((f) => [f, f === 'log_recency' ? x : rnd()])) });
    }
  }
  const first = trainAndDecide(rows, null, '2026-09-01');
  assert.equal(first.status, 'champion', first.decision_reason);
  assert.ok(first.metrics.validation.model.auc > first.metrics.validation.rule_baseline.auc);
  assert.equal(first.score_deciles.length, 9);
  const champion = { features: first.features, coefficients: first.coefficients };
  const second = trainAndDecide(rows, champion, '2026-09-02');
  assert.equal(second.status, 'candidate', 'the same data cannot beat itself by the required margin');
  assert.match(second.decision_reason, /champion/);
});

test('another seller sees none of A\'s models, predictions or runs; B\'s worker cannot score A', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A);
    await asWorker(A, () => db.query('SELECT public.ml_score_churn($1::date)', ['2026-09-17']));
    await db.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify(ownerOf(B))]);
    for (const t of ['ml_models', 'ml_predictions', 'ml_runs']) {
      assert.equal((await q1(`SELECT count(*)::int n FROM public.${t} WHERE seller_id = $1`, [A])).n, 0, t);
    }
    await asWorker(B, () => db.query('SELECT public.ml_score_churn($1::date)', ['2026-09-17']));
    const leaked = await asRole(db, 'none', () => q1(
      "SELECT count(*)::int n FROM public.ml_predictions p JOIN public.customers c ON c.id = p.customer_id WHERE p.as_of = '2026-09-17' AND p.seller_id <> c.seller_id"));
    assert.equal(leaked.n, 0);
  });
});
