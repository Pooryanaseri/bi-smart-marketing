// Migration 0033: next-purchase (30 days) and CLV (180 days) models on the registry (PDF §21).
// Rolled-back transactions on the dev database, plus unit tests of the regression math.
import { after, before, test } from 'node:test';
import assert from 'node:assert/strict';
import { randomUUID } from 'node:crypto';
import { SEED_ANCHOR, seedUuid } from '../scripts/seed.mjs';
import { asClaims, asRole, client, expectSqlError, ownerOf } from './helpers.mjs';
import { fitLinear, predictLinear, regressionMetrics, spearman, topDecileCapture } from '../src/lib/ml/linreg.mjs';
import { SPECS, trainAndDecide } from '../scripts/jobs/train-models.mjs';

const A = seedUuid('seller:negarin');
const B = seedUuid('seller:arian');
const JOB = (seller) => ({ sub: '00000000-0000-0000-0000-00000000a0ba', role: 'authenticated', seller_id: seller });
const FEATURES = SPECS.clv_180d.features;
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
const clearChampion = (seller, key) => asRole(db, 'none', () => db.query(
  "UPDATE public.ml_models SET status = 'retired', retired_at = now() WHERE seller_id = $1 AND model_key = $2 AND status = 'champion'", [seller, key]));
const newCustomer = async () => (await q1('INSERT INTO public.customers (code) VALUES ($1) RETURNING id', [`MM-${randomUUID().slice(0, 8)}`])).id;
const invoice = (customer, day, profit, status = 'completed') => db.query(
  `INSERT INTO public.invoices (customer_id, order_number, status, subtotal, total_amount, net_profit, purchased_at)
   VALUES ($1, $2, $3, 1000000, 1000000, $4::numeric, $5::date + time '12:00')`, [customer, `MM-${randomUUID().slice(0, 8)}`, status, profit, day]);
const clvDoc = (version) => ({
  model_key: 'clv_180d', version, status: 'champion', algorithm: 'ridge_regression_log_target', horizon_days: 180, as_of: SEED_ANCHOR,
  target_definition: 'test', training: { rows: 0 }, metrics: { validation: { model: { mae: 1 } } }, decision_reason: 'test',
  features: { names: FEATURES, mean: Object.fromEntries(FEATURES.map((f) => [f, 0.5])), std: Object.fromEntries(FEATURES.map((f) => [f, 1.5])) },
  coefficients: { intercept: 2.1, smearing: 1.12, weights: Object.fromEntries(FEATURES.map((f, i) => [f, f === 'log_net_profit' ? 0.4 : f === 'log_recency' ? -0.3 : 0.02 * i])) },
  score_deciles: [1e5, 2e5, 3e5, 4e5, 5e5, 6e5, 7e5, 8e5, 9e5],
});

// monthly cutoffs for synthetic trainer data (14 months: enough to purge a 180-day label horizon)
const monthly = (c) => new Date(Date.UTC(2025, 7 + c, 1)).toISOString().slice(0, 10);

test('only the worker runs the generic dataset, scorer and live check; unknown models are refused', async () => {
  for (const role of ['authenticated', 'anon']) {
    for (const f of ['public.ml_customer_dataset(date,text,integer)', 'public.ml_score(text,date)', 'public.ml_evaluate(text,date)']) {
      assert.equal((await q1("SELECT has_function_privilege($1, $2, 'EXECUTE') AS x", [role, f])).x, false, `${role} ${f}`);
    }
  }
  await asClaims(db, ownerOf(A), () => asWorker(A, async () => {
    await expectSqlError(db, "SELECT public.ml_score('nope', $1::date)", [SEED_ANCHOR], '22023');
    await expectSqlError(db, "SELECT * FROM public.ml_customer_dataset($1::date, 'nope')", [SEED_ANCHOR], '22023');
  }));
  // a stored prediction carries a probability or a money value
  await asClaims(db, ownerOf(A), () => asRole(db, 'none', () => expectSqlError(db, `INSERT INTO public.ml_predictions (seller_id, model_key, model_version, source, customer_id, as_of, horizon_days, explanation)
    SELECT $1, 'clv_180d', 'x', 'model', id, '2026-01-01', 180, '{}' FROM public.customers WHERE seller_id = $1 LIMIT 1`, [A], '23514')));
});

test('labels: next purchase within 30 days and 180-day net profit, from valid completed invoices only (GR-08)', async () => {
  await asClaims(db, ownerOf(A), async () => {
    const c = await newCustomer();
    await invoice(c, '2026-03-01', 200_000);
    await invoice(c, '2026-04-20', 300_000);                // inside both horizons of their cutoffs
    await invoice(c, '2026-05-01', 9_000_000, 'cancelled');  // never counted
    await invoice(c, '2026-05-02', 9_000_000, 'fraudulent');
    await invoice(c, '2026-09-10', 150_000);
    const rows = await asWorker(A, async () => ({
      clv: (await db.query("SELECT cutoff::text, label, rule_value, features FROM public.ml_customer_dataset($1::date, 'clv_180d') WHERE customer_id = $2", [SEED_ANCHOR, c])).rows,
      next: (await db.query("SELECT cutoff::text, label, rule_value FROM public.ml_customer_dataset($1::date, 'next_purchase_30d') WHERE customer_id = $2", [SEED_ANCHOR, c])).rows,
    }));
    // clv cutoffs are as_of - 180 - 30k: 2026-04-04 + 180 days = 2026-10-01 holds April and September, never the cancelled or fraudulent ones
    const clvAt = rows.clv.find((r) => r.cutoff === '2026-04-04');
    assert.equal(Number(clvAt.label), 300_000 + 150_000);
    assert.equal(Number(clvAt.features.log_net_profit), Number(Math.log(1 + 2).toFixed(6)), 'point-in-time: only the March profit is known');
    // the rule: AOV · 180 / IPI · margin; with one purchase customer_rfm uses the seller's median IPI
    const rf = await q1("SELECT aov, ipi_days, (evidence -> 'values' ->> 'avg_margin')::numeric AS m FROM public.customer_rfm('2026-04-04') WHERE customer_id = $1", [c]);
    assert.ok(Number(rf.ipi_days) > 0);
    assert.equal(Number(clvAt.rule_value), Math.round(Number(rf.aov) * 180 / Number(rf.ipi_days) * Number(rf.m) * 100) / 100);
    // next-purchase cutoffs are as_of - 30 - 30k: 2026-09-01 -> purchase on 09-10 -> 1; 2026-08-02 -> nothing until 09-01 -> 0
    assert.equal(Number(rows.next.find((r) => r.cutoff === '2026-09-01').label), 1);
    assert.equal(Number(rows.next.find((r) => r.cutoff === '2026-08-02').label), 0);
    // the rule is min(1, 30 / IPI): two purchases 50 days apart before 2026-08-02
    assert.equal(Number(rows.next.find((r) => r.cutoff === '2026-08-02').rule_value).toFixed(4), (30 / 50).toFixed(4));
  });
});

test('CLV scoring: SQL equals the JS model; money in predicted_value with the top contributions; idempotent', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A, 'clv_180d');
    const day = '2026-09-15', d = clvDoc('t-clv');
    const r = await asWorker(A, async () => {
      await db.query('SELECT public.ml_register_model($1::jsonb)', [JSON.stringify(d)]);
      return [(await q1("SELECT public.ml_score('clv_180d', $1::date) AS r", [day])).r, (await q1("SELECT public.ml_score('clv_180d', $1::date) AS r", [day])).r];
    });
    assert.deepEqual([r[0].source, r[1].scored], ['model', 0]);
    assert.ok(r[0].scored > 0 && r[0].psi !== null);
    const rows = await asRole(db, 'none', async () => (await db.query(
      `SELECT p.probability, p.predicted_value, p.explanation,
              app.ml_feature_vector(x.recency_days, x.lifetime_orders, x.frequency, x.monetary, x.aov, x.ipi_days, x.return_rate, x.discount_ratio,
                                    x.net_profit, (x.evidence -> 'values' ->> 'avg_margin')::numeric) AS f
         FROM public.ml_predictions p JOIN public.customer_rfm($2::date) x ON x.seller_id = p.seller_id AND x.customer_id = p.customer_id
        WHERE p.seller_id = $1 AND p.as_of = $2::date AND p.model_version = 't-clv'`, [A, day])).rows);
    assert.equal(rows.length, r[0].scored);
    const m = { names: FEATURES, mean: d.features.mean, std: d.features.std, scale: 100000, intercept: d.coefficients.intercept,
      weights: d.coefficients.weights, smearing: d.coefficients.smearing };
    for (const row of rows) {
      assert.equal(row.probability, null);
      const js = predictLinear(m, row.f);
      assert.ok(Math.abs(Number(row.predicted_value) - js) <= 0.01 + js * 1e-9, `${row.predicted_value} vs ${js}`);
      assert.equal(row.explanation.top_contributions.length, 3);
    }
  });
});

test('fallback: without a champion each model scores its rule, labelled and explained', async () => {
  await asClaims(db, ownerOf(A), async () => {
    for (const key of ['next_purchase_30d', 'clv_180d']) await clearChampion(A, key);
    const day = '2026-09-16';
    await asWorker(A, async () => {
      for (const key of ['next_purchase_30d', 'clv_180d']) assert.equal((await q1('SELECT public.ml_score($1, $2::date) AS r', [key, day])).r.source, 'rule_fallback');
    });
    const bad = await q1(`SELECT count(*)::int n FROM public.ml_predictions p JOIN public.customer_rfm($1::date) x ON x.customer_id = p.customer_id
      WHERE p.as_of = $1::date AND p.source = 'rule_fallback' AND p.model_key IN ('next_purchase_30d', 'clv_180d')
        AND coalesce(p.probability, p.predicted_value) <> CASE p.model_key
              WHEN 'next_purchase_30d' THEN round(CASE WHEN x.ipi_days > 0 THEN least(1, 30 / x.ipi_days) ELSE 0 END, 5)
              ELSE round(CASE WHEN x.ipi_days > 0 THEN greatest(0, x.aov * 180 / x.ipi_days * (x.evidence -> 'values' ->> 'avg_margin')::numeric) ELSE 0 END, 2) END`, [day]);
    assert.equal(bad.n, 0);
    const kinds = (await db.query("SELECT model_key, bool_and(probability IS NOT NULL) p, bool_and(predicted_value IS NOT NULL) v FROM public.ml_predictions WHERE as_of = $1::date AND model_key <> 'churn_logreg' GROUP BY 1 ORDER BY 1", [day])).rows;
    assert.deepEqual(kinds.map((k) => `${k.model_key}:${k.p}:${k.v}`), ['clv_180d:false:true', 'next_purchase_30d:true:false']);
  });
});

test('live check of CLV: 180-day-old predictions against the profit that came', async () => {
  await asClaims(db, ownerOf(A), async () => {
    await clearChampion(A, 'clv_180d');
    const past = '2026-03-01';
    const r = await asWorker(A, async () => {
      await db.query("SELECT public.ml_score('clv_180d', $1::date)", [past]);
      return (await q1("SELECT public.ml_evaluate('clv_180d', $1::date) AS r", [SEED_ANCHOR])).r;
    });
    const exp = await q1(`SELECT count(*)::int n, round(avg(abs(p.predicted_value - coalesce(f.profit, 0))), 4) mae, round(avg(coalesce(f.profit, 0)), 4) y
      FROM public.ml_predictions p LEFT JOIN LATERAL (SELECT sum(i.net_profit) profit FROM public.v_valid_invoices i WHERE i.customer_id = p.customer_id
        AND i.status = 'completed' AND i.purchased_at >= app.day_start($1::date) AND i.purchased_at < app.day_start($1::date + 180)) f ON true
      WHERE p.model_key = 'clv_180d' AND p.as_of = $1::date`, [past]);
    assert.deepEqual([r.evaluated, Number(r.mae), Number(r.observed_mean), r.brier], [exp.n, Number(exp.mae), Number(exp.y), undefined]);
  });
});

test('isolation: B scores its own customers only and sees none of A\'s new predictions', async () => {
  await asClaims(db, ownerOf(B), async () => {
    await asWorker(B, () => db.query("SELECT public.ml_score('clv_180d', '2026-09-18')"));
    assert.equal((await q1("SELECT count(*)::int n FROM public.ml_predictions WHERE seller_id <> $1", [B])).n, 0);
    const leaked = await asRole(db, 'none', () => q1(`SELECT count(*)::int n FROM public.ml_predictions p JOIN public.customers c ON c.id = p.customer_id
      WHERE p.as_of = '2026-09-18' AND p.seller_id <> c.seller_id`));
    assert.equal(leaked.n, 0);
  });
});

test('ridge on a log target recovers a known relation, with an unbiased mean (smearing)', () => {
  let s = 11;
  const rnd = () => { s = (s * 16807) % 2147483647; return s / 2147483647; };
  const rows = [], ys = [];
  for (let i = 0; i < 2000; i++) {
    const x = rnd() * 3, noise = (rnd() - 0.5) * 0.6;
    rows.push({ a: x, b: rnd() });
    ys.push(100000 * (Math.exp(0.5 + 0.8 * x + noise) - 1));
  }
  const m = fitLinear(rows, ys, ['a', 'b'], { lambda: 0.0001, scale: 100000 });
  assert.ok(Math.abs(m.weights.a / m.std.a - 0.8) < 0.03, `slope ${m.weights.a / m.std.a}`);
  assert.ok(Math.abs(m.weights.b) < 0.05);
  const pred = rows.map((r) => predictLinear(m, r));
  const meanP = pred.reduce((x, y) => x + y, 0) / pred.length, meanY = ys.reduce((x, y) => x + y, 0) / ys.length;
  assert.ok(Math.abs(meanP / meanY - 1) < 0.03, `mean ratio ${meanP / meanY}`);
});

test('ranking metrics: Spearman and top-decile capture match hand computations', () => {
  assert.equal(spearman([1, 2, 3, 4], [10, 20, 30, 40]), 1);
  assert.equal(spearman([1, 2, 3, 4], [40, 30, 20, 10]), -1);
  assert.equal(spearman([1, 1, 1], [1, 2, 3]), null);
  const actual = [100, 0, 0, 0, 0, 0, 0, 0, 0, 100];
  assert.equal(topDecileCapture([10, 1, 1, 1, 1, 1, 1, 1, 1, 2], actual), 0.5);
  assert.equal(regressionMetrics([1, 3], [2, 2]).mae, 1);
});

test('trainer: CLV is promoted only if it also finds the most valuable customers; thin data keeps the rule', () => {
  let s = 5;
  const rnd = () => { s = (s * 16807) % 2147483647; return s / 2147483647; };
  const make = (ruleIsTruth) => {
    const rows = [];
    for (let c = 0; c < 14; c++) for (let i = 0; i < 60; i++) {
      const x = rnd() * 3, y = 100000 * (Math.exp(0.5 + x + (rnd() - 0.5) * 0.4) - 1);
      rows.push({ cutoff: monthly(c), label: y, rule_value: ruleIsTruth ? y : 500000,
        features: Object.fromEntries(FEATURES.map((f) => [f, f === 'log_net_profit' ? x : rnd()])) });
    }
    return rows;
  };
  const good = trainAndDecide('clv_180d', make(false), null, '2026-09-01');
  assert.equal(good.status, 'champion', good.decision_reason);
  assert.ok(good.coefficients.smearing > 0 && good.score_deciles.length === 9);
  // no training label window reaches into the validation period
  const firstVal = good.training.validation_cutoffs[0];
  assert.ok(good.training.train_cutoffs.length > 0);
  for (const c of good.training.train_cutoffs) assert.ok(Date.parse(c) + 180 * 86400000 <= Date.parse(firstVal), c);
  assert.ok(good.training.train_rows < good.training.rows - good.training.validation_rows, 'the purge gap drops recent train cutoffs');
  const perfectRule = trainAndDecide('clv_180d', make(true), null, '2026-09-01');
  assert.equal(perfectRule.status, 'candidate', 'a rule that is already the truth cannot be beaten');
  const thin = trainAndDecide('next_purchase_30d', make(false).slice(0, 100).map((r) => ({ ...r, label: r.label > 300000 ? 1 : 0 })), null, '2026-09-01');
  assert.equal(thin.status, 'rejected');
});
