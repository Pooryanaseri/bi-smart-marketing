// Prediction models are shown inactive until the data is enough, with what is still missing (src/modules/ml/readiness.mjs).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { modelReadiness } from '../src/modules/ml/readiness.mjs';

test('a champion is active; too little data says how much is missing; trained but not better says so', () => {
  assert.equal(modelReadiness([{ status: 'candidate', version: 'v2', training: {}, metrics: {} }, { status: 'champion', version: 'v1', training: {}, metrics: {} }], 'logistic').state, 'active');
  const thin = modelReadiness([{ status: 'rejected', version: '2026-10-01.insufficient', training: { train_rows: 161, train_positives: 35, validation_rows: 48, min_train_rows: 200, min_class: 20 }, metrics: {} }], 'logistic');
  assert.equal(thin.state, 'waiting_data');
  assert.deepEqual(thin.progress.map((p) => [p.have, p.need]), [[161, 200], [35, 20], [126, 20], [48, 30]]);
  const up = modelReadiness([{ status: 'rejected', version: 'x.insufficient', training: { train_treated: 31, train_control: 19, minimums: { treated: 200, control: 100 } }, metrics: {} }], 'uplift');
  assert.deepEqual(up.progress.map((p) => [p.have, p.need]), [[31, 200], [19, 100]]);
  assert.equal(modelReadiness([{ status: 'candidate', version: '2026-10-01', training: {}, metrics: {} }], 'linear_log').state, 'rules_better');
  assert.equal(modelReadiness([], 'logistic').state, 'not_trained');
});
