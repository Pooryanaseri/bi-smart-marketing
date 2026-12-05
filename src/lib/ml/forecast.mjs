// Weekly sales forecasting (PDF §21: sales and seasonal forecast). Plain JS, deterministic, no deps.
// Four explainable methods compete on a rolling-origin backtest; the 4-week moving average is the
// rule baseline (PDF phase 1) and the fallback. A method only replaces it when its backtest WAPE is
// at least 2% lower. The 80% band comes from the chosen method's own backtest errors.
// calendar_holt (0144): Holt on the series with the calendar effects (Nowruz, tourist season, paydays;
// src/lib/ml/calendar.mjs) taken out, then put back for the weeks ahead; each effect is estimated from
// the store's own weeks with that flag against the centred 9-week level, and only from 2+ occurrences.

export const MA_WEEKS = 4, SEASON_WEEKS = 52, BACKTEST_ORIGINS = 8, BACKTEST_HORIZON = 4;
export const MIN_WEEKS = 16, MIN_NONZERO_WEEKS = 8;

const mean = (xs) => (xs.length ? xs.reduce((s, x) => s + x, 0) / xs.length : 0);
const sum = (xs) => xs.reduce((s, x) => s + x, 0);

/** Mean of the last 4 weeks, flat. */
export function movingAverage(y, h) {
  const level = mean(y.slice(-MA_WEEKS));
  return { yhat: Array(h).fill(level), params: { weeks: MA_WEEKS, level: +level.toFixed(2) } };
}

/** Holt's linear trend, damped; α, β, φ chosen on a small grid by in-sample one-step squared error. */
export function holtDamped(y, h) {
  let best = null;
  for (const alpha of [0.1, 0.2, 0.3, 0.5]) for (const beta of [0.05, 0.1, 0.2]) for (const phi of [0.8, 0.9, 0.98]) {
    let l = y[0], b = y.length > 1 ? y[1] - y[0] : 0, sse = 0;
    for (let t = 1; t < y.length; t++) {
      const f = l + phi * b;
      sse += (y[t] - f) ** 2;
      const nl = alpha * y[t] + (1 - alpha) * f;
      b = beta * (nl - l) + (1 - beta) * phi * b;
      l = nl;
    }
    if (!best || sse < best.sse) best = { sse, alpha, beta, phi, l, b };
  }
  const yhat = [];
  let damp = 0;
  for (let k = 1; k <= h; k++) { damp += best.phi ** k; yhat.push(best.l + damp * best.b); }
  return { yhat, params: { alpha: best.alpha, beta: best.beta, phi: best.phi, level: +best.l.toFixed(2), trend: +best.b.toFixed(2) } };
}

/** Same weeks last year (3-week centred mean) × this year's level vs last year's over the last 8 weeks. */
export function seasonalRatio(y, h) {
  const n = y.length;
  if (n < SEASON_WEEKS + 8) return null;
  const ly = sum(y.slice(n - 8 - SEASON_WEEKS, n - SEASON_WEEKS));
  const ratio = ly > 0 ? Math.min(4, Math.max(0.25, sum(y.slice(-8)) / ly)) : 1;
  const yhat = [];
  for (let k = 1; k <= h; k++) {
    const t = n - 1 + k - SEASON_WEEKS;
    const win = [t - 1, t, t + 1].filter((i) => i >= 0 && i < n).map((i) => y[i]);
    yhat.push(mean(win) * ratio);
  }
  return { yhat, params: { season_weeks: SEASON_WEEKS, level_ratio: +ratio.toFixed(4) } };
}

export const MIN_FLAG_WEEKS = 2;
const factorOf = (f, factors) => Object.entries(factors).reduce((m, [k, v]) => m * (1 + v.effect * (f?.[k] ?? 0)), 1);

/**
 * The effect of each calendar flag, in turn (Nowruz first): mean(y / (centred 9-week median × the effects already
 * found)) − 1 over weeks at least half inside it, 2+ weeks needed; so overlapping flags (the Nowruz holidays are tourist
 * season too) do not count the same spike twice. Clamped to −50%…+200%.
 */
export function calendarFactors(y, flags) {
  const n = y.length, level = [];
  const median = (xs) => { const s = [...xs].sort((a, b) => a - b); return s.length % 2 ? s[(s.length - 1) / 2] : (s[s.length / 2 - 1] + s[s.length / 2]) / 2; };
  for (let t = 0; t < n; t++) level.push(median(y.slice(Math.max(0, t - 4), Math.min(n, t + 5))));
  const out = {};
  for (const k of Object.keys(flags[0] ?? {})) {
    const r = [];
    for (let t = 0; t < n; t++) {
      const base = level[t] * factorOf(flags[t], out);
      if (flags[t][k] >= 0.5 && base > 0) r.push(y[t] / base);
    }
    if (r.length >= MIN_FLAG_WEEKS) out[k] = { effect: +Math.min(2, Math.max(-0.5, mean(r) - 1)).toFixed(4), weeks: r.length };
  }
  return out;
}

/** Holt on the calendar-adjusted series, the effects put back for the weeks ahead; null without flags or effects. */
export function calendarHolt(y, h, ctx) {
  const flags = ctx?.flags;
  if (!flags || flags.length < y.length + h) return null;
  const factors = calendarFactors(y, flags.slice(0, y.length));
  if (!Object.keys(factors).length) return null;
  const adj = y.map((v, t) => v / factorOf(flags[t], factors));
  const base = holtDamped(adj, h);
  return { yhat: base.yhat.map((v, k) => v * factorOf(flags[y.length + k], factors)), params: { ...base.params, calendar: factors } };
}

export const METHODS = { moving_average: movingAverage, holt_damped: holtDamped, seasonal_ratio: seasonalRatio, calendar_holt: calendarHolt };

const quantile = (xs, q) => {
  if (!xs.length) return 0;
  const s = [...xs].sort((a, b) => a - b);
  return s[Math.min(s.length - 1, Math.floor(q * s.length))];
};

/** Rolling-origin backtest: from each of the last 8 weeks, forecast 1..4 weeks ahead with only the data before it. */
export function backtest(y, name, { origins = BACKTEST_ORIGINS, horizon = BACKTEST_HORIZON, flags } = {}) {
  const n = y.length, errs = [], byH = Array.from({ length: horizon }, () => []);
  let absY = 0, sumE = 0, recentError = 0, recentActual = 0;
  for (let o = n - origins; o < n; o++) {
    if (o < MA_WEEKS + 4) continue;
    const f = METHODS[name](y.slice(0, o), horizon, flags ? { flags: flags.slice(0, o + horizon) } : undefined);
    if (!f) return null;
    for (let k = 0; k < horizon && o + k < n; k++) {
      const e = f.yhat[k] - y[o + k];
      if (o >= n - Math.ceil(origins/2)) { recentError += Math.abs(e); recentActual += Math.abs(y[o+k]); }
      errs.push(Math.abs(e)); byH[k].push(Math.abs(e)); absY += Math.abs(y[o + k]); sumE += e;
    }
  }
  if (!errs.length) return null;
  const train = y.slice(0, n - origins);
  const naive = mean(train.slice(1).map((v, i) => Math.abs(v - train[i])));
  return {
    n: errs.length,
    recentWape: recentActual > 0 ? recentError / recentActual : null,
    wape: absY > 0 ? sum(errs) / absY : null,
    mase: naive > 0 ? mean(errs) / naive : null,
    bias: absY > 0 ? sumE / absY : null,
    q80: byH.map((e) => quantile(e.length ? e : errs, 0.8)),
  };
}

/**
 * Forecast one weekly series. Returns {method, reason, backtests, forecast: [{horizon_weeks, yhat, lo, hi}]}
 * or {method: 'none', reason} below the minimum data. nonNegative clips revenue and units at 0. flags: calendar flags
 * per week, history then the h weeks ahead (y.length + h); without them calendar_holt does not compete.
 */
export function forecastSeries(y, h, { nonNegative = true, flags } = {}) {
  const nonzero = y.filter((v) => v !== 0).length;
  if (y.length < MIN_WEEKS || nonzero < MIN_NONZERO_WEEKS) {
    return { method: 'none', reason: `insufficient history: ${y.length} weeks (${nonzero} with sales); needs ${MIN_WEEKS} weeks and ${MIN_NONZERO_WEEKS} with sales`, backtests: {}, forecast: [] };
  }
  const backtests = {};
  for (const name of Object.keys(METHODS)) {
    if (name === 'calendar_holt' && !flags) continue;
    const b = backtest(y, name, { flags });
    // every method is backtested on the same origins, so seasonal_ratio needs a full season + 8 weeks
    // before the earliest of the BACKTEST_ORIGINS origins
    backtests[name] = b ?? { unavailable: name === 'seasonal_ratio' ? `needs ${SEASON_WEEKS + 8 + BACKTEST_ORIGINS} weeks of history`
      : name === 'calendar_holt' ? `no calendar flag seen in ${MIN_FLAG_WEEKS}+ weeks yet` : 'not enough data' };
  }
  const ma = backtests.moving_average;
  let method = 'moving_average', reason = 'baseline (4-week moving average); challengers must match recent origins and improve overall WAPE';
  const cands = Object.entries(backtests).filter(([k, b]) => k !== 'moving_average' && b.wape != null && b.recentWape != null && ma.recentWape != null && b.recentWape <= ma.recentWape).sort((a, b) => a[1].wape - b[1].wape);
  if (cands.length && ma.wape != null) {
    const [name, b] = cands[0];
    if (b.wape < ma.wape * 0.98) { method = name; reason = `backtest WAPE ${b.wape.toFixed(3)} vs moving average ${ma.wape.toFixed(3)}`; }
    else reason = `no method beat the moving average by 2% (best ${name} WAPE ${b.wape.toFixed(3)} vs ${ma.wape.toFixed(3)})`;
  }
  const f = METHODS[method](y, h, flags ? { flags } : undefined);
  const q = backtests[method].q80 ?? [];
  const forecast = f.yhat.map((v, i) => {
    const band = (q[Math.min(i, q.length - 1)] ?? 0) * (i >= q.length ? Math.sqrt((i + 1) / q.length) : 1);
    const yhat = nonNegative ? Math.max(0, v) : v;
    return { horizon_weeks: i + 1, yhat, lo: nonNegative ? Math.max(0, yhat - band) : yhat - band, hi: yhat + band };
  });
  return { method, reason, params: f.params, backtests, forecast };
}
