// Logistic regression with L2 and the validation metrics the PDF asks for (§21):
// AUC, Brier score, log loss and calibration bins. Plain JS, deterministic, no deps.
// Features arrive already transformed by SQL (app.churn_feature_vector); this file
// only standardises, fits and measures.

/** Column means and standard deviations (std 0 -> 1, so a constant feature is harmless). */
export function standardizer(rows, names) {
  const mean = {}, std = {};
  for (const f of names) {
    const xs = rows.map((r) => Number(r[f]));
    const m = xs.reduce((a, x) => a + x, 0) / xs.length;
    const v = xs.reduce((a, x) => a + (x - m) ** 2, 0) / xs.length;
    mean[f] = m; std[f] = Math.sqrt(v) || 1;
  }
  return { mean, std };
}

const sigmoid = (z) => (z >= 0 ? 1 / (1 + Math.exp(-z)) : Math.exp(z) / (1 + Math.exp(z)));

export function predict(model, row) {
  let z = model.intercept;
  for (const f of model.names) z += model.weights[f] * ((Number(row[f]) - model.mean[f]) / model.std[f]);
  return sigmoid(z);
}

/** Full-batch gradient descent on the mean log loss + (lambda/2)·||w||² (intercept not penalised). */
export function fit(rows, labels, names, { lambda = 0.01, lr = 0.5, iterations = 3000 } = {}) {
  const { mean, std } = standardizer(rows, names);
  const X = rows.map((r) => names.map((f) => (Number(r[f]) - mean[f]) / std[f]));
  const n = X.length, k = names.length;
  let b = 0;
  const w = new Array(k).fill(0);
  for (let it = 0; it < iterations; it++) {
    let gb = 0;
    const gw = new Array(k).fill(0);
    for (let i = 0; i < n; i++) {
      let z = b;
      for (let j = 0; j < k; j++) z += w[j] * X[i][j];
      const e = sigmoid(z) - labels[i];
      gb += e;
      for (let j = 0; j < k; j++) gw[j] += e * X[i][j];
    }
    b -= (lr * gb) / n;
    for (let j = 0; j < k; j++) w[j] -= lr * (gw[j] / n + lambda * w[j]);
  }
  return { names, mean, std, intercept: b, weights: Object.fromEntries(names.map((f, j) => [f, w[j]])) };
}

/** Area under the ROC curve (Mann-Whitney with tie correction). null when one class is missing. */
export function auc(scores, labels) {
  const idx = scores.map((s, i) => [s, labels[i]]).sort((a, b) => a[0] - b[0]);
  let rank = 1, sumPos = 0, nPos = 0;
  for (let i = 0; i < idx.length;) {
    let j = i;
    while (j < idx.length && idx[j][0] === idx[i][0]) j++;
    const avg = (rank + rank + (j - i) - 1) / 2;
    for (let t = i; t < j; t++) if (Number(idx[t][1]) === 1) { sumPos += avg; nPos++; }   // 1, true or '1'
    rank += j - i; i = j;
  }
  const nNeg = idx.length - nPos;
  if (nPos === 0 || nNeg === 0) return null;
  return (sumPos - (nPos * (nPos + 1)) / 2) / (nPos * nNeg);
}

export const brier = (p, y) => p.reduce((a, x, i) => a + (x - y[i]) ** 2, 0) / p.length;

export function logLoss(p, y) {
  const eps = 1e-6;
  return -p.reduce((a, x, i) => {
    const q = Math.min(1 - eps, Math.max(eps, x));
    return a + (y[i] ? Math.log(q) : Math.log(1 - q));
  }, 0) / p.length;
}

/** Calibration: mean predicted vs observed rate in equal-width probability bins. */
export function calibration(p, y, bins = 5) {
  const out = Array.from({ length: bins }, (_, b) => ({ from: b / bins, to: (b + 1) / bins, n: 0, predicted: 0, observed: 0 }));
  p.forEach((x, i) => {
    if (!Number.isFinite(x)) throw new Error('calibration: a non-finite probability (do the feature names match the model?)');
    const b = Math.min(bins - 1, Math.floor(x * bins));
    out[b].n++; out[b].predicted += x; out[b].observed += y[i];
  });
  return out.filter((b) => b.n > 0).map((b) => ({ ...b, predicted: +(b.predicted / b.n).toFixed(4), observed: +(b.observed / b.n).toFixed(4) }));
}

/** Decile edges of a score distribution: the baseline for population stability (PSI) at scoring time. */
export function decileEdges(scores) {
  const s = [...scores].sort((a, b) => a - b);
  return Array.from({ length: 9 }, (_, i) => s[Math.min(s.length - 1, Math.floor(((i + 1) * s.length) / 10))]);
}

export function metrics(p, y) {
  return { auc: round(auc(p, y)), brier: round(brier(p, y)), log_loss: round(logLoss(p, y)), n: y.length, positives: y.filter(Boolean).length };
}
const round = (x) => (x === null ? null : +x.toFixed(4));
