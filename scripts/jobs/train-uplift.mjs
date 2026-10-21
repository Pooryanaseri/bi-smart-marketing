#!/usr/bin/env node
// Weekly job: train the uplift model per seller (migration 0045, T-learner), and score customers with the
// champion only.
//
//   node scripts/jobs/train-uplift.mjs [--as-of=YYYY-MM-DD]
//
// 1. dataset: every customer assigned to a campaign whose window is complete (uplift_dataset; features at
//    the campaign's start day, outcome in its own window, valid invoices only)
// 2. split by campaign time: the latest campaigns (>= 30% of rows) validate; a training campaign's window
//    must end before the first validation campaign starts (no leakage)
// 3. fit one logistic regression per arm; uplift = P(buy | treated) − P(buy | control)
// 4. promote only if, on validation, the Qini coefficient's bootstrap 5th percentile is above 0 (better
//    than random targeting) and it is not worse than the current champion; else the campaign rules stay
// 5. the champion scores every customer (uplift_scores); campaigns use it only if they ask for it
import { createHash } from 'node:crypto';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';
import { VALUE_FEATURES } from './train-models.mjs';
import { decileEdges } from '../../src/lib/ml/logreg.mjs';
import { fitTLearner, qini, qiniBootstrap, scoreTLearner } from '../../src/lib/ml/uplift.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0c4';
export const MODEL_KEY = 'uplift_tlearner';
export const MIN = { treated: 200, control: 100, positivesPerArm: 20, valTreated: 100, valControl: 50 };
const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86400000).toISOString().slice(0, 10);

const asModel = (m) => ({ names: m.names, mean: m.mean, std: m.std, intercept: m.intercept, weights: m.weights });
const round6 = (m) => ({ intercept: +m.intercept.toFixed(6), weights: Object.fromEntries(m.names.map((f) => [f, +m.weights[f].toFixed(6)])),
  mean: m.mean, std: m.std, names: m.names });

/** Pure decision (unit-tested). rows: {campaign_id, start_day, window_days, group_name, features, converted}. */
export function decideUplift(rows, champion, asOf, names = VALUE_FEATURES) {
  const camps = [...new Map(rows.map((r) => [r.campaign_id, { id: r.campaign_id, start: r.start_day, end: addDays(r.start_day, r.window_days) }])).values()]
    .sort((a, b) => (a.start < b.start ? -1 : a.start > b.start ? 1 : a.id < b.id ? -1 : 1));
  const count = (ids) => rows.filter((r) => ids.has(r.campaign_id)).length;
  const val = new Set();
  for (let i = camps.length - 1; i >= 0 && (val.size === 0 || count(val) < 0.3 * rows.length); i--) val.add(camps[i].id);
  const firstVal = camps.filter((c) => val.has(c.id)).map((c) => c.start).sort()[0];
  const trainIds = new Set(camps.filter((c) => !val.has(c.id) && c.end <= firstVal).map((c) => c.id));
  const train = rows.filter((r) => trainIds.has(r.campaign_id)), test = rows.filter((r) => val.has(r.campaign_id));
  const arm = (rs, g) => rs.filter((r) => r.group_name === g);
  const pos = (rs) => rs.filter((r) => Number(r.converted) > 0).length;
  const base = {
    model_key: MODEL_KEY, algorithm: 'uplift_t_learner_logistic', horizon_days: Math.max(7, Math.min(365, Math.round(
      rows.reduce((a, r) => a + Number(r.window_days), 0) / Math.max(1, rows.length)) || 7)), as_of: asOf,
    target_definition: 'P(valid completed purchase in the campaign window | message) − P(... | no message), per customer',
    training: { campaigns: camps.length, train_campaigns: trainIds.size, validation_campaigns: val.size, rows: rows.length,
      train_treated: arm(train, 'treatment').length, train_control: arm(train, 'control').length,
      validation_treated: arm(test, 'treatment').length, validation_control: arm(test, 'control').length,
      split: 'by campaign time; train campaigns end before the first validation campaign starts', minimums: MIN },
  };
  const thin = arm(train, 'treatment').length < MIN.treated || arm(train, 'control').length < MIN.control
    || pos(arm(train, 'treatment')) < MIN.positivesPerArm || pos(arm(train, 'control')) < MIN.positivesPerArm
    || arm(test, 'treatment').length < MIN.valTreated || arm(test, 'control').length < MIN.valControl;
  if (thin) {
    return { ...base, version: `${asOf}.insufficient`, status: 'rejected', features: { names }, metrics: {},
      decision_reason: `insufficient experiment data: train ${arm(train, 'treatment').length} treated / ${arm(train, 'control').length} control `
        + `(${pos(arm(train, 'treatment'))} / ${pos(arm(train, 'control'))} buyers), validation ${arm(test, 'treatment').length} / ${arm(test, 'control').length}; `
        + 'campaigns keep their segment rules' };
  }
  const m = fitTLearner(train, names);
  const sc = test.map((r) => scoreTLearner(m, r.features).uplift);
  const tr = test.map((r) => r.group_name === 'treatment'), y = test.map((r) => Number(r.converted));
  // by campaign: validation pools several campaigns with different control shares and base rates
  const strata = test.map((r) => r.campaign_id);
  const q = qini(sc, tr, y, 10, strata), b = qiniBootstrap(sc, tr, y, { strata });
  let qChamp = null;
  if (champion?.coefficients?.treatment && champion.features?.names?.length === names.length) {
    const cm = { treatment: asModel(champion.coefficients.treatment), control: asModel(champion.coefficients.control) };
    qChamp = qini(test.map((r) => scoreTLearner(cm, r.features).uplift), tr, y, 10, strata);
  }
  const beatsRandom = q && b && b.lo > 0;
  const beatsChampion = !qChamp || q.coefficient >= qChamp.coefficient;
  const coefficients = { treatment: round6(m.treatment), control: round6(m.control) };
  const hash = createHash('sha256').update(JSON.stringify(coefficients)).digest('hex').slice(0, 8);
  const status = beatsRandom && beatsChampion ? 'champion' : 'candidate';
  const fmt = (x) => (x == null ? '—' : x.toFixed(4));
  return {
    ...base, version: `${asOf}.${hash}`, status, features: { names, transform: 'app.ml_feature_vector (SQL), at the campaign start day' },
    coefficients,
    metrics: { validation: { qini: q, qini_bootstrap_90: b, previous_champion_qini: qChamp?.coefficient ?? null,
      mean_predicted_uplift: +(sc.reduce((a, x) => a + x, 0) / sc.length).toFixed(5) } },
    score_deciles: decileEdges(sc),
    decision_reason: status === 'champion'
      ? `promoted: validation Qini ${fmt(q.coefficient)} (90% bootstrap ${fmt(b.lo)}..${fmt(b.hi)}) > random${qChamp ? ` and >= champion ${fmt(qChamp.coefficient)}` : ''}`
      : `kept as candidate: ${beatsRandom ? '' : `not better than random targeting (Qini ${fmt(q?.coefficient)}, lower bound ${fmt(b?.lo)}) `}${beatsChampion ? '' : `below the champion (${fmt(qChamp?.coefficient)})`}`.trim(),
  };
}

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const t0 = Date.now();
    const rows = (await client.query('SELECT campaign_id, start_day::text, window_days, group_name, features, converted FROM public.uplift_dataset($1::date)', [asOf])).rows;
    const champion = (await client.query('SELECT public.ml_champion($1) AS c', [MODEL_KEY])).rows[0].c;
    const doc = decideUplift(rows, champion, asOf);
    doc.duration_ms = Date.now() - t0;
    const reg = (await client.query('SELECT public.ml_register_model($1::jsonb) AS r', [JSON.stringify(doc)])).rows[0].r;
    const live = (await client.query('SELECT public.ml_champion($1) AS c', [MODEL_KEY])).rows[0].c;
    let scored = null;
    if (live?.coefficients?.treatment) {
      const cm = { treatment: asModel(live.coefficients.treatment), control: asModel(live.coefficients.control) };
      const feats = (await client.query('SELECT customer_id, features FROM public.uplift_features($1::date)', [asOf])).rows;
      const out = feats.map((f) => { const s = scoreTLearner(cm, f.features); return { customer_id: f.customer_id, p_treatment: s.p_treatment, p_control: s.p_control }; });
      scored = (await client.query('SELECT public.store_uplift_scores($1, $2::date, $3::jsonb) AS r', [live.id, asOf, JSON.stringify(out)])).rows[0].r.stored;
    }
    await client.query('COMMIT');
    return { ...reg, version: doc.version, reason: doc.decision_reason, scored };
  } catch (e) {
    await client.query('ROLLBACK').catch(() => {});
    throw e;
  }
}

export async function main() {
  const arg = (name) => process.argv.find((a) => a.startsWith(`--${name}=`))?.split('=')[1];
  const asOf = arg('as-of') ?? (process.env.ANALYTICS_AS_OF?.trim() || defaultAsOf());
  if (!/^\d{4}-\d{2}-\d{2}$/.test(asOf)) throw new Error(`invalid as-of date: ${asOf}`);
  const client = new pg.Client({ connectionString: jobsDatabaseUrl() });
  await client.connect();
  let failed = 0;
  try {
    for (const s of await activeSellers(client)) {
      try {
        const r = await runSeller(client, s.id, asOf);
        console.log(`✓ ${s.name}: ${r.duplicate ? `already trained ${r.version}` : `${r.status} ${r.version} — ${r.reason}`}${r.scored != null ? `; ${r.scored} customers scored` : ''}`);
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
  main().catch((e) => { console.error(`❌ train-uplift.mjs: ${e.message}`); process.exit(1); });
}
