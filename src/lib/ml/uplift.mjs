// Uplift modelling (migration 0045): a two-model T-learner (one logistic regression per arm) and the
// Qini evaluation. Plain JS, deterministic. Uplift = P(buy | message, x) − P(buy | no message, x).
import { fit, predict } from './logreg.mjs';

/**
 * Qini curve at 10 cut points and its coefficient. Rows are ranked by predicted uplift (highest first);
 * at each cut the incremental buyers are Yt − Yc·Nt/Nc (control scaled to the treated count), per treated
 * customer of the whole sample. The coefficient is the area between that curve and the straight line of
 * random targeting: > 0 means the ranking finds the customers a message moves better than chance.
 * With strata (the campaign of each row), control buyers are scaled by their own campaign's treated/control
 * ratio: pooling campaigns with different control shares and base rates otherwise gives a positive Qini to a
 * model with no uplift at all, when its score merely tells the campaigns apart (Simpson; review 0058).
 */
export function qini(scores, treated, y, cuts = 10, strata = null) {
  const idx = scores.map((s, i) => i).sort((a, b) => scores[b] - scores[a] || a - b);
  const totT = treated.filter(Boolean).length;
  if (!totT || totT === treated.length) return null;
  let ratio = null;
  if (strata) {
    const nT = new Map(), nC = new Map();
    strata.forEach((s, i) => (treated[i] ? nT : nC).set(s, ((treated[i] ? nT : nC).get(s) ?? 0) + 1));
    ratio = new Map([...nT.keys()].map((s) => [s, nC.get(s) ? nT.get(s) / nC.get(s) : 0]));
  }
  const curve = [];
  let nt = 0, nc = 0, yt = 0, yc = 0, ycScaled = 0, k = 0;
  for (let c = 1; c <= cuts; c++) {
    const end = Math.round((c / cuts) * idx.length);
    for (; k < end; k++) {
      const i = idx[k];
      if (treated[i]) { nt++; yt += y[i]; } else { nc++; yc += y[i]; if (ratio) ycScaled += y[i] * (ratio.get(strata[i]) ?? 0); }
    }
    curve.push({ share: c / cuts, gain: (yt - (ratio ? ycScaled : nc ? (yc * nt) / nc : 0)) / totT });
  }
  const total = curve[curve.length - 1].gain;
  const coefficient = curve.reduce((a, p) => a + (p.gain - p.share * total) / cuts, 0);
  return { coefficient, overall_uplift: total, curve: curve.map((p) => ({ share: p.share, gain: +p.gain.toFixed(5) })) };
}

/** Deterministic PRNG (Park–Miller) for the bootstrap. */
const prng = (seed) => { let s = seed % 2147483647 || 1; return () => { s = (s * 16807) % 2147483647; return s / 2147483647; }; };

/** Percentile bootstrap of the Qini coefficient (resampling customers within each stratum), 5th and 95th percentiles. */
export function qiniBootstrap(scores, treated, y, { reps = 200, seed = 7, strata = null } = {}) {
  const rnd = prng(seed), out = [];
  const groups = strata ? [...new Set(strata)].map((g) => strata.flatMap((s, i) => (s === g ? [i] : []))) : [scores.map((_, i) => i)];
  for (let r = 0; r < reps; r++) {
    const s = [], t = [], yy = [], st = [];
    for (const members of groups) {
      for (let k = 0; k < members.length; k++) {
        const j = members[Math.floor(rnd() * members.length)];
        s.push(scores[j]); t.push(treated[j]); yy.push(y[j]); st.push(strata ? strata[j] : null);
      }
    }
    const q = qini(s, t, yy, 10, strata ? st : null);
    if (q) out.push(q.coefficient);
  }
  out.sort((a, b) => a - b);
  const at = (p) => out[Math.min(out.length - 1, Math.max(0, Math.floor(p * out.length)))];
  return out.length ? { lo: at(0.05), hi: at(0.95), reps: out.length } : null;
}

/** Fit both arms. rows: {group: 'treatment'|'control', features, converted}. */
export function fitTLearner(rows, names, opts = { lambda: 0.1, lr: 0.5, iterations: 1500 }) {
  const t = rows.filter((r) => r.group_name === 'treatment'), c = rows.filter((r) => r.group_name === 'control');
  return {
    treatment: fit(t.map((r) => r.features), t.map((r) => Number(r.converted)), names, opts),
    control: fit(c.map((r) => r.features), c.map((r) => Number(r.converted)), names, opts),
  };
}

export const scoreTLearner = (m, features) => {
  const pt = predict(m.treatment, features), pc = predict(m.control, features);
  return { p_treatment: pt, p_control: pc, uplift: pt - pc };
};
