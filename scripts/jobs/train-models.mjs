#!/usr/bin/env node
// Weekly job: train every customer model per seller (PDF §21, champion/challenger).
//
//   node scripts/jobs/train-models.mjs [--as-of=YYYY-MM-DD] [--model=churn_logreg|next_purchase_30d|clv_180d]
//
// 1. dataset: monthly cutoffs whose label is already known (ml_customer_dataset; features come
//    from SQL, point-in-time, valid invoices only; the definition of each model is app.ml_spec)
// 2. split by time: the 2 most recent cutoffs validate, the older ones train (no leakage)
// 3. logistic models: L2 logistic regression, AUC / Brier / log loss / calibration
//    CLV: ridge regression on ln(1 + profit / 100,000) with smearing; MAE / Spearman / top-decile capture
// 4. promote only if it beats both the rule (the fallback) and the current champion on the same
//    validation rows (logistic: AUC + Brier; CLV: MAE + Spearman + top-decile capture); else keep it
//    as candidate (or rejected when the data is too thin)
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent per
// (seller, model, version): the version is the as-of day + a hash of the coefficients.
import { createHash } from 'node:crypto';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';
import { calibration, decileEdges, fit, metrics, predict } from '../../src/lib/ml/logreg.mjs';
import { fitLinear, predictLinear, regressionMetrics } from '../../src/lib/ml/linreg.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0ba';
const CUTOFFS = 12, VALIDATION_CUTOFFS = 2;
export const MIN_TRAIN_ROWS = 200, MIN_CLASS = 20, MIN_VALIDATION_ROWS = 30;
export const CHURN_FEATURES = ['log_recency', 'log_orders', 'log_frequency', 'log_monetary', 'log_aov', 'single_purchase',
  'recency_over_ipi', 'return_rate', 'discount_ratio'];
export const VALUE_FEATURES = [...CHURN_FEATURES, 'log_net_profit', 'avg_margin'];

/** Mirrors app.ml_spec (SQL is the source of the target and the rule; this adds the learning side). */
export const SPECS = {
  churn_logreg: { kind: 'logistic', horizon: 90, features: CHURN_FEATURES,
    target: 'no valid completed purchase within 90 days after the cutoff' },
  next_purchase_30d: { kind: 'logistic', horizon: 30, features: VALUE_FEATURES,
    target: 'a valid completed purchase within 30 days after the cutoff' },
  clv_180d: { kind: 'linear_log', horizon: 180, scale: 100000, features: VALUE_FEATURES,
    target: 'Σ net profit (after discount and wallet) of valid completed purchases within 180 days after the cutoff' },
};

/** Equal-count bins of the prediction: mean predicted vs mean actual (calibration of a money model). */
function valueCalibration(p, y, bins = 5) {
  const idx = p.map((x, i) => [x, y[i]]).sort((a, b) => a[0] - b[0]);
  const size = Math.ceil(idx.length / bins);
  return Array.from({ length: bins }, (_, b) => idx.slice(b * size, (b + 1) * size)).filter((g) => g.length).map((g) => ({
    from: Math.round(g[0][0]), to: Math.round(g[g.length - 1][0]), n: g.length,
    predicted: Math.round(g.reduce((s, x) => s + x[0], 0) / g.length), observed: Math.round(g.reduce((s, x) => s + x[1], 0) / g.length),
  }));
}

/** A champion trained on other features (a changed spec) cannot score these rows: it is not compared. */
const sameFeatures = (champion, names) => Array.isArray(champion.features?.names)
  && champion.features.names.length === names.length && champion.features.names.every((n) => names.includes(n));
const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);

/** Pure decision (unit-tested): train, validate, compare. rows: {cutoff, features, rule_value, label}. */
export function trainAndDecide(key, rows, champion, asOf) {
  const spec = SPECS[key];
  if (!spec) throw new Error(`unknown model ${key}`);
  const names = spec.features, logistic = spec.kind === 'logistic';
  const cutoffs = [...new Set(rows.map((r) => r.cutoff))].sort();
  const valCut = new Set(cutoffs.slice(-VALIDATION_CUTOFFS));
  // purge: a training row's label window (cutoff + horizon) must close before the first validation
  // cutoff; otherwise train labels see the validation period (temporal leakage)
  const firstVal = [...valCut][0];
  const trainCut = cutoffs.filter((c) => !valCut.has(c) && addDays(c, spec.horizon) <= firstVal);
  const trainSet = new Set(trainCut);
  const train = rows.filter((r) => trainSet.has(r.cutoff)), val = rows.filter((r) => valCut.has(r.cutoff));
  const yT = train.map((r) => Number(r.label)), yV = val.map((r) => Number(r.label));
  const pos = yT.filter((y) => y > 0).length, neg = yT.length - pos;
  const base = {
    model_key: key, algorithm: logistic ? 'logistic_regression_l2' : 'ridge_regression_log_target', horizon_days: spec.horizon, as_of: asOf,
    target_definition: spec.target,
    training: { cutoffs, train_cutoffs: trainCut, validation_cutoffs: [...valCut], rows: rows.length, train_rows: train.length, validation_rows: val.length,
      train_positives: pos, split: `time-based: the 2 most recent cutoffs validate; train cutoffs end ${spec.horizon} days (the label horizon) before them`, min_train_rows: MIN_TRAIN_ROWS, min_class: MIN_CLASS },
  };
  const thin = train.length < MIN_TRAIN_ROWS || pos < MIN_CLASS || val.length < MIN_VALIDATION_ROWS
    || (logistic && (neg < MIN_CLASS || yV.every((y) => y === yV[0])));
  if (thin) {
    return { ...base, version: `${asOf}.insufficient`, status: 'rejected', features: { names }, metrics: {},
      decision_reason: `insufficient data: ${train.length} train rows (${pos} ${logistic ? 'positive' : 'with profit'} / ${neg} other), ${val.length} validation rows; the rule stays` };
  }
  const X = (rs) => rs.map((r) => r.features);
  const ruleV = val.map((r) => Number(r.rule_value));
  let model, pV, mModel, mRule, mChamp = null, beatsRule, beatsChampion, coefficients, cal, trainMetrics;
  if (logistic) {
    model = fit(X(train), yT, names, { lambda: 0.05, lr: 0.5, iterations: 2000 });
    pV = val.map((r) => predict(model, r.features));
    mModel = metrics(pV, yV);
    mRule = metrics(ruleV.map((p) => Math.min(0.99, Math.max(0.01, p))), yV);
    if (champion?.coefficients && sameFeatures(champion, names)) {
      const cm = { names: champion.features.names, mean: champion.features.mean, std: champion.features.std,
        intercept: champion.coefficients.intercept, weights: champion.coefficients.weights };
      mChamp = metrics(val.map((r) => predict(cm, r.features)), yV);
    }
    beatsRule = mModel.auc >= mRule.auc + 0.01 && mModel.brier <= mRule.brier;
    beatsChampion = !mChamp || (mModel.auc >= mChamp.auc + 0.005 && mModel.brier <= mChamp.brier);
    coefficients = { intercept: +model.intercept.toFixed(6), weights: Object.fromEntries(names.map((f) => [f, +model.weights[f].toFixed(6)])) };
    cal = calibration(pV, yV);
    trainMetrics = metrics(train.map((r) => predict(model, r.features)), yT);
  } else {
    model = fitLinear(X(train), yT, names, { lambda: 0.05, scale: spec.scale });
    pV = val.map((r) => predictLinear(model, r.features));
    mModel = regressionMetrics(pV, yV);
    mRule = regressionMetrics(ruleV, yV);
    if (champion?.coefficients && sameFeatures(champion, names)) {
      const cm = { names: champion.features.names, mean: champion.features.mean, std: champion.features.std, scale: spec.scale,
        intercept: champion.coefficients.intercept, weights: champion.coefficients.weights, smearing: champion.coefficients.smearing };
      mChamp = regressionMetrics(val.map((r) => predictLinear(cm, r.features)), yV);
    }
    // lower error, better overall order AND no worse at finding the most valuable 10% (what targeting uses)
    const sp = (m) => m.spearman ?? -1, cap = (m) => m.top_decile_capture ?? 0;
    beatsRule = mModel.mae <= mRule.mae * 0.98 && sp(mModel) >= sp(mRule) && cap(mModel) >= cap(mRule) - 0.02;
    beatsChampion = !mChamp || (mModel.mae <= mChamp.mae * 0.99 && sp(mModel) >= sp(mChamp) - 0.01 && cap(mModel) >= cap(mChamp) - 0.02);
    coefficients = { intercept: +model.intercept.toFixed(6), weights: Object.fromEntries(names.map((f) => [f, +model.weights[f].toFixed(6)])),
      smearing: +model.smearing.toFixed(6) };
    cal = valueCalibration(pV, yV);
    trainMetrics = regressionMetrics(train.map((r) => predictLinear(model, r.features)), yT);
  }
  const hash = createHash('sha256').update(JSON.stringify(coefficients)).digest('hex').slice(0, 8);
  const status = beatsRule && beatsChampion ? 'champion' : 'candidate';
  const score = (m) => (logistic ? `AUC ${m.auc}` : `MAE ${m.mae}, Spearman ${m.spearman}, top-decile capture ${m.top_decile_capture}`);
  const second = (m) => (logistic ? `Brier ${m.brier} not worse` : `mean predicted ${m.mean_predicted} vs actual ${m.mean_actual}`);
  return {
    ...base, version: `${asOf}.${hash}`, status,
    features: { names, mean: model.mean, std: model.std, transform: 'app.ml_feature_vector (SQL)', ...(logistic ? {} : { target_transform: `ln(1 + y / ${spec.scale})` }) },
    coefficients,
    metrics: { kind: spec.kind, validation: { model: mModel, rule_baseline: mRule, previous_champion: mChamp }, calibration: cal, train: trainMetrics },
    // drift baseline: the population the model was validated (and promoted) on - the most recent cutoffs
    score_deciles: decileEdges(pV),
    decision_reason: status === 'champion'
      ? `promoted: validation ${score(mModel)} vs rule ${score(mRule)}${mChamp ? ` and champion ${score(mChamp)}` : ''}; ${second(mModel)}`
      : `kept as candidate: ${beatsRule ? '' : `does not beat the rule (${score(mModel)} vs ${score(mRule)}) `}${beatsChampion ? '' : `does not beat the champion (${score(mModel)} vs ${score(mChamp)})`}`.trim(),
  };
}

async function runSeller(client, sellerId, asOf, keys) {
  const out = [];
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    for (const key of keys) {
      const t0 = Date.now();
      const rows = (await client.query('SELECT cutoff::text AS cutoff, customer_id, features, rule_value, label FROM public.ml_customer_dataset($1::date, $2, $3)',
        [asOf, key, CUTOFFS])).rows;
      const champion = (await client.query('SELECT public.ml_champion($1) AS c', [key])).rows[0].c;
      const doc = trainAndDecide(key, rows, champion, asOf);
      doc.duration_ms = Date.now() - t0;
      const r = (await client.query('SELECT public.ml_register_model($1::jsonb) AS r', [JSON.stringify(doc)])).rows[0].r;
      out.push({ key, ...r, version: doc.version, reason: doc.decision_reason });
    }
    await client.query('COMMIT');
    return out;
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

export async function main(onlyKey) {
  const arg = (name) => process.argv.find((a) => a.startsWith(`--${name}=`))?.split('=')[1];
  const asOf = arg('as-of') ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const only = onlyKey ?? arg('model');
  if (only && !SPECS[only]) throw new Error(`unknown model: ${only}`);
  const keys = only ? [only] : Object.keys(SPECS);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        for (const r of await runSeller(client, s.id, asOf, keys)) {
          console.log(`✓ ${s.name} · ${r.key}: ${r.duplicate ? `already trained ${r.version} (registered earlier; nothing changed)` : `${r.status} ${r.version} — ${r.reason}`}`);
        }
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    }
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ train-models.mjs: ${e.message}`); process.exit(1); });
}
