#!/usr/bin/env node
// Weekly job: train the churn model per seller (PDF §21: logistic regression, champion/challenger).
//
//   node scripts/jobs/train-churn.mjs [--as-of=YYYY-MM-DD]
//
// 1. dataset: monthly cutoffs whose 90-day label is already known (ml_churn_dataset; features
//    come from SQL, point-in-time, valid invoices only)
// 2. split by time: the 2 most recent cutoffs validate, the older ones train (no leakage)
// 3. fit L2 logistic regression; validate AUC / Brier / log loss / calibration
// 4. promote only if it beats both the rule (customer_rfm churn_probability, the fallback)
//    and the current champion on the same validation rows; else keep it as candidate/rejected
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent per
// (seller, version): the version is the as-of day + a hash of the coefficients.
import { createHash } from 'node:crypto';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';
import { calibration, decileEdges, fit, metrics, predict } from '../../src/lib/ml/logreg.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0ba';
const HORIZON = 90, CUTOFFS = 12, VALIDATION_CUTOFFS = 2;
export const MIN_TRAIN_ROWS = 200, MIN_CLASS = 20, MIN_VALIDATION_ROWS = 30;
const FEATURES = ['log_recency', 'log_orders', 'log_frequency', 'log_monetary', 'log_aov', 'single_purchase',
  'recency_over_ipi', 'return_rate', 'discount_ratio'];

/** Pure decision (unit-tested): train, validate, compare. Returns the model document to register. */
export function trainAndDecide(rows, champion, asOf) {
  const cutoffs = [...new Set(rows.map((r) => r.cutoff))].sort();
  const valCut = new Set(cutoffs.slice(-VALIDATION_CUTOFFS));
  const train = rows.filter((r) => !valCut.has(r.cutoff)), val = rows.filter((r) => valCut.has(r.cutoff));
  const yT = train.map((r) => r.churned), yV = val.map((r) => r.churned);
  const pos = yT.filter(Boolean).length, neg = yT.length - pos;
  const base = {
    model_key: 'churn_logreg', algorithm: 'logistic_regression_l2', horizon_days: HORIZON, as_of: asOf,
    target_definition: `no valid completed purchase within ${HORIZON} days after the cutoff`,
    training: { cutoffs, validation_cutoffs: [...valCut], rows: rows.length, train_rows: train.length, validation_rows: val.length,
      train_positives: pos, split: 'time-based: the 2 most recent cutoffs validate', min_train_rows: MIN_TRAIN_ROWS, min_class: MIN_CLASS },
  };
  if (train.length < MIN_TRAIN_ROWS || pos < MIN_CLASS || neg < MIN_CLASS || val.length < MIN_VALIDATION_ROWS
      || yV.every((y) => y === yV[0])) {
    return { ...base, version: `${asOf}.insufficient`, status: 'rejected', features: { names: FEATURES }, metrics: {},
      decision_reason: `insufficient data: ${train.length} train rows (${pos} churned / ${neg} retained), ${val.length} validation rows; the rule stays` };
  }
  const model = fit(train.map((r) => r.features), yT, FEATURES, { lambda: 0.05, lr: 0.5, iterations: 2000 });
  const pV = val.map((r) => predict(model, r.features));
  const ruleV = val.map((r) => Math.min(0.99, Math.max(0.01, Number(r.rule_probability))));
  const mModel = metrics(pV, yV), mRule = metrics(ruleV, yV);
  let mChamp = null;
  if (champion?.coefficients) {
    const cm = { names: champion.features.names, mean: champion.features.mean, std: champion.features.std,
      intercept: champion.coefficients.intercept, weights: champion.coefficients.weights };
    mChamp = metrics(val.map((r) => predict(cm, r.features)), yV);
  }
  const beatsRule = mModel.auc >= mRule.auc + 0.01 && mModel.brier <= mRule.brier;
  const beatsChampion = !mChamp || (mModel.auc >= mChamp.auc + 0.005 && mModel.brier <= mChamp.brier);
  const coefficients = { intercept: +model.intercept.toFixed(6), weights: Object.fromEntries(FEATURES.map((f) => [f, +model.weights[f].toFixed(6)])) };
  const hash = createHash('sha256').update(JSON.stringify(coefficients)).digest('hex').slice(0, 8);
  const status = beatsRule && beatsChampion ? 'champion' : 'candidate';
  return {
    ...base, version: `${asOf}.${hash}`, status,
    features: { names: FEATURES, mean: model.mean, std: model.std, transform: 'app.churn_feature_vector (SQL)' },
    coefficients,
    metrics: { validation: { model: mModel, rule_baseline: mRule, previous_champion: mChamp }, calibration: calibration(pV, yV),
      train: metrics(train.map((r) => predict(model, r.features)), yT) },
    // drift baseline: the population the model was validated (and promoted) on - the most recent cutoffs
    score_deciles: decileEdges(pV),
    decision_reason: status === 'champion'
      ? `promoted: validation AUC ${mModel.auc} vs rule ${mRule.auc}${mChamp ? ` and champion ${mChamp.auc}` : ''}; Brier ${mModel.brier} not worse`
      : `kept as candidate: ${beatsRule ? '' : `does not beat the rule (AUC ${mModel.auc} vs ${mRule.auc}, Brier ${mModel.brier} vs ${mRule.brier}) `}${beatsChampion ? '' : `does not beat the champion (AUC ${mModel.auc} vs ${mChamp.auc})`}`.trim(),
  };
}

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const t0 = Date.now();
    const rows = (await client.query('SELECT cutoff::text AS cutoff, customer_id, features, rule_probability, churned FROM public.ml_churn_dataset($1::date, $2, $3)',
      [asOf, HORIZON, CUTOFFS])).rows;
    const champion = (await client.query("SELECT public.ml_champion('churn_logreg') AS c")).rows[0].c;
    const doc = trainAndDecide(rows, champion, asOf);
    doc.duration_ms = Date.now() - t0;
    const r = (await client.query('SELECT public.ml_register_model($1::jsonb) AS r', [JSON.stringify(doc)])).rows[0].r;
    await client.query('COMMIT');
    return { ...r, version: doc.version, reason: doc.decision_reason };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

async function main() {
  const arg = process.argv.find((a) => a.startsWith('--as-of='))?.split('=')[1];
  const asOf = arg ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id, asOf);
        console.log(`✓ ${s.name}: ${r.duplicate ? `already trained ${r.version} (registered earlier; nothing changed)` : `${r.status} ${r.version} — ${r.reason}`}`);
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

if (import.meta.url === `file://${process.argv[1]}`) {
  main().catch((e) => { console.error(`❌ train-churn.mjs: ${e.message}`); process.exit(1); });
}
