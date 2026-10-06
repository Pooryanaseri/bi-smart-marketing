// Ridge regression on a log target, for money predictions (CLV, PDF §21). Plain JS, deterministic.
// The target is t = ln(1 + y / scale); predictions return to money with Duan's smearing factor so
// the mean is not biased low: ŷ = scale·(e^ẑ·smearing − 1), never below 0.
import { standardizer } from './logreg.mjs';

/** Solve A x = b (Gaussian elimination with partial pivoting); A is small (features + 1). */
function solve(A, b) {
  const n = b.length, M = A.map((row, i) => [...row, b[i]]);
  for (let c = 0; c < n; c++) {
    let p = c;
    for (let r = c + 1; r < n; r++) if (Math.abs(M[r][c]) > Math.abs(M[p][c])) p = r;
    [M[c], M[p]] = [M[p], M[c]];
    for (let r = c + 1; r < n; r++) {
      const f = M[r][c] / M[c][c];
      for (let k = c; k <= n; k++) M[r][k] -= f * M[c][k];
    }
  }
  const x = new Array(n).fill(0);
  for (let r = n - 1; r >= 0; r--) {
    let s = M[r][n];
    for (let k = r + 1; k < n; k++) s -= M[r][k] * x[k];
    x[r] = s / M[r][r];
  }
  return x;
}

export const toTarget = (y, scale) => Math.log(1 + Math.max(0, Number(y)) / scale);

/** Closed-form ridge: (XᵀX + n·λ·I) w = Xᵀt on standardised features; the intercept is not penalised. */
export function fitLinear(rows, ys, names, { lambda = 0.05, scale = 100000 } = {}) {
  const { mean, std } = standardizer(rows, names);
  const X = rows.map((r) => [1, ...names.map((f) => (Number(r[f]) - mean[f]) / std[f])]);
  const t = ys.map((y) => toTarget(y, scale));
  const k = names.length + 1, n = X.length;
  const A = Array.from({ length: k }, (_, i) => Array.from({ length: k }, (_, j) => X.reduce((s, x) => s + x[i] * x[j], 0) + (i === j && i > 0 ? n * lambda : 0)));
  const b = Array.from({ length: k }, (_, i) => X.reduce((s, x, r) => s + x[i] * t[r], 0));
  const w = solve(A, b);
  const z = X.map((x) => x.reduce((s, v, j) => s + v * w[j], 0));
  const smearing = z.reduce((s, zi, r) => s + Math.exp(t[r] - zi), 0) / n;
  return { names, mean, std, scale, intercept: w[0], weights: Object.fromEntries(names.map((f, j) => [f, w[j + 1]])), smearing };
}

export function predictLinear(model, row) {
  let z = model.intercept;
  for (const f of model.names) z += model.weights[f] * ((Number(row[f]) - model.mean[f]) / model.std[f]);
  z = Math.max(-30, Math.min(20, z));
  return Math.max(0, model.scale * (Math.exp(z) * (model.smearing ?? 1) - 1));
}

const ranks = (xs) => {
  const idx = xs.map((x, i) => [x, i]).sort((a, b) => a[0] - b[0]);
  const r = new Array(xs.length);
  for (let i = 0; i < idx.length;) {
    let j = i;
    while (j < idx.length && idx[j][0] === idx[i][0]) j++;
    for (let t = i; t < j; t++) r[idx[t][1]] = (i + j - 1) / 2 + 1;
    i = j;
  }
  return r;
};

/** Spearman rank correlation (ties averaged): does the model order customers by value? null if constant. */
export function spearman(a, b) {
  const ra = ranks(a), rb = ranks(b), n = a.length;
  const ma = ra.reduce((s, x) => s + x, 0) / n, mb = rb.reduce((s, x) => s + x, 0) / n;
  let num = 0, da = 0, db = 0;
  for (let i = 0; i < n; i++) { num += (ra[i] - ma) * (rb[i] - mb); da += (ra[i] - ma) ** 2; db += (rb[i] - mb) ** 2; }
  return da && db ? num / Math.sqrt(da * db) : null;
}

/** Share of the actual total captured by the top 10% of predictions (targeting quality). */
export function topDecileCapture(pred, actual) {
  const total = actual.reduce((s, y) => s + Math.max(0, y), 0);
  if (!total) return null;
  const k = Math.max(1, Math.ceil(pred.length / 10));
  const top = pred.map((p, i) => [p, actual[i]]).sort((a, b) => b[0] - a[0]).slice(0, k);
  return top.reduce((s, [, y]) => s + Math.max(0, y), 0) / total;
}

const r4 = (x) => (x === null ? null : +x.toFixed(4));
export function regressionMetrics(pred, actual) {
  const n = actual.length;
  const mae = pred.reduce((s, p, i) => s + Math.abs(p - actual[i]), 0) / n;
  const rmse = Math.sqrt(pred.reduce((s, p, i) => s + (p - actual[i]) ** 2, 0) / n);
  return { n, mae: Math.round(mae), rmse: Math.round(rmse), spearman: r4(spearman(pred, actual)), top_decile_capture: r4(topDecileCapture(pred, actual)),
           mean_predicted: Math.round(pred.reduce((s, x) => s + x, 0) / n), mean_actual: Math.round(actual.reduce((s, x) => s + x, 0) / n) };
}
