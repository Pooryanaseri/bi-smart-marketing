// Unit tests of the model math (no database).
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { auc, brier, calibration, decileEdges, fit, logLoss, predict } from '../src/lib/ml/logreg.mjs';

test('AUC: perfect, inverted, random ties and missing class', () => {
  assert.equal(auc([0.1, 0.2, 0.8, 0.9], [0, 0, 1, 1]), 1);
  assert.equal(auc([0.9, 0.8, 0.2, 0.1], [0, 0, 1, 1]), 0);
  assert.equal(auc([0.5, 0.5, 0.5, 0.5], [0, 1, 0, 1]), 0.5);
  assert.equal(auc([0.1, 0.2], [1, 1]), null);
});

test('Brier and log loss match hand computations', () => {
  assert.ok(Math.abs(brier([0.8, 0.3], [1, 0]) - (0.04 + 0.09) / 2) < 1e-12);
  assert.ok(Math.abs(logLoss([0.8, 0.3], [1, 0]) - -(Math.log(0.8) + Math.log(0.7)) / 2) < 1e-12);
});

test('fit learns a separable signal and stays calibrated on a known-probability sample', () => {
  // deterministic pseudo-random data: P(y=1) = sigmoid(2x - 1)
  let seed = 7;
  const rnd = () => ((seed = (seed * 1103515245 + 12345) % 2 ** 31) / 2 ** 31);
  const rows = [], y = [];
  for (let i = 0; i < 4000; i++) {
    const x = rnd() * 4 - 2, noise = rnd() * 10;
    rows.push({ x, noise });
    y.push(rnd() < 1 / (1 + Math.exp(-(2 * x - 1))) ? 1 : 0);
  }
  const m = fit(rows, y, ['x', 'noise'], { lambda: 0.001 });
  const slope = m.weights.x / m.std.x;
  assert.ok(Math.abs(slope - 2) < 0.25, `slope ${slope}`);
  assert.ok(Math.abs(m.weights.noise) < 0.15, 'an irrelevant feature gets ~0 weight');
  const p = rows.map((r) => predict(m, r));
  assert.ok(auc(p, y) > 0.8);
  for (const b of calibration(p, y)) if (b.n > 200) assert.ok(Math.abs(b.predicted - b.observed) < 0.06, JSON.stringify(b));
});

test('decile edges split a uniform sample into tenths', () => {
  const e = decileEdges(Array.from({ length: 1000 }, (_, i) => i / 1000));
  assert.equal(e.length, 9);
  assert.ok(Math.abs(e[4] - 0.5) < 0.01);
});
