#!/usr/bin/env node
// Train only the churn model (PDF §21). The training logic for every model is train-models.mjs.
//
//   node scripts/jobs/train-churn.mjs [--as-of=YYYY-MM-DD]
import { isMain } from '../lib/is-main.mjs';
import { main, MIN_TRAIN_ROWS, trainAndDecide as decide } from './train-models.mjs';

export { MIN_TRAIN_ROWS };
/** The churn decision with the 0032 row shape ({cutoff, features, rule_probability, churned}). */
export const trainAndDecide = (rows, champion, asOf) => decide('churn_logreg',
  rows.map((r) => ({ cutoff: r.cutoff, features: r.features, rule_value: r.rule_probability ?? r.rule_value, label: r.churned ?? r.label })), champion, asOf);

if (isMain(import.meta.url)) {
  main('churn_logreg').catch((e) => { console.error(`❌ train-churn.mjs: ${e.message}`); process.exit(1); });
}
