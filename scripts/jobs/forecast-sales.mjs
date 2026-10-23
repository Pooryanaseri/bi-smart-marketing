#!/usr/bin/env node
// Weekly job: sales forecast per seller (PDF §21), stored with its backtest evidence.
//
//   node scripts/jobs/forecast-sales.mjs [--as-of=YYYY-MM-DD]
//
// History: sales_history_for_forecast (complete Iranian weeks before as_of; valid completed invoices
// only, GR-08). Scopes: the seller (revenue, net profit, units; 12 weeks ahead), each category
// (revenue, units; 8 weeks), each product (units; 4 weeks, the restock signal). Methods compete on a
// rolling-origin backtest (src/lib/ml/forecast.mjs); the moving average is the fallback.
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent per
// (seller, as_of): a second run of the same day stores nothing.
import { createHash } from 'node:crypto';
import pg from 'pg';
import { activeSellers, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';
import { BACKTEST_HORIZON, BACKTEST_ORIGINS, forecastSeries, MA_WEEKS, MIN_NONZERO_WEEKS, MIN_WEEKS, SEASON_WEEKS } from '../../src/lib/ml/forecast.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0bc';
export const PLAN = [
  { scope: 'seller', metric: 'revenue', h: 12 }, { scope: 'seller', metric: 'net_profit', h: 12 }, { scope: 'seller', metric: 'units', h: 12 },
  { scope: 'category', metric: 'revenue', h: 8 }, { scope: 'category', metric: 'units', h: 8 },
  { scope: 'product', metric: 'units', h: 4 },
];
const CONFIG = { MA_WEEKS, SEASON_WEEKS, BACKTEST_ORIGINS, BACKTEST_HORIZON, MIN_WEEKS, MIN_NONZERO_WEEKS, methods: ['moving_average', 'holt_damped', 'seasonal_ratio'], promote: 'WAPE <= 0.98 x moving average' };
export const VERSION_HASH = createHash('sha256').update(JSON.stringify(CONFIG)).digest('hex').slice(0, 8);

const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86_400_000).toISOString().slice(0, 10);
const r2 = (x) => Math.round(x * 100) / 100;
const r4 = (x) => (x == null ? null : Math.round(x * 10000) / 10000);

/** Pure (unit-tested): weekly history rows -> the document store_sales_forecast takes. */
export function buildForecast(history, asOf) {
  const series = new Map();
  for (const r of history) {
    const k = `${r.scope}|${r.scope_id ?? ''}|${r.metric}`;
    if (!series.has(k)) series.set(k, { scope: r.scope, scope_id: r.scope_id, metric: r.metric, weeks: [], values: [] });
    const s = series.get(k);
    // a SQL date read as a Date sits at LOCAL midnight: its calendar fields, not toISOString (a day early east of UTC)
    const w = r.week_start;
    s.weeks.push(typeof w === 'string' ? w : `${w.getFullYear()}-${String(w.getMonth() + 1).padStart(2, '0')}-${String(w.getDate()).padStart(2, '0')}`);
    s.values.push(Number(r.value));
  }
  const forecasts = [], backtests = [];
  for (const p of PLAN) {
    for (const s of [...series.values()].filter((x) => x.scope === p.scope && x.metric === p.metric)) {
      const order = s.weeks.map((w, i) => [w, s.values[i]]).sort((a, b) => a[0].localeCompare(b[0]));
      const y = order.map((x) => x[1]);
      const lastWeek = order.at(-1)?.[0];
      const out = forecastSeries(y, p.h, { nonNegative: p.metric !== 'net_profit' });
      const key = { scope: s.scope, scope_id: s.scope_id, metric: s.metric };
      if (out.method === 'none') {
        backtests.push({ ...key, method: 'none', chosen: true, n: 0, detail: { reason: out.reason, weeks: y.length } });
        continue;
      }
      for (const [method, b] of Object.entries(out.backtests)) {
        backtests.push({ ...key, method, chosen: method === out.method, wape: r4(b.wape), mase: r4(b.mase), bias: r4(b.bias), n: b.n ?? 0,
          detail: { ...(b.unavailable ? { unavailable: b.unavailable } : { q80: (b.q80 ?? []).map(r2) }),
                    ...(method === out.method ? { reason: out.reason, params: out.params, weeks: y.length } : {}) } });
      }
      for (const f of out.forecast) {
        forecasts.push({ ...key, week_start: addDays(lastWeek, 7 * f.horizon_weeks), horizon_weeks: f.horizon_weeks, method: out.method,
          yhat: r2(f.yhat), lo: r2(Math.min(f.lo, f.yhat)), hi: r2(Math.max(f.hi, f.yhat)) });
      }
    }
  }
  return { as_of: asOf, model_version: `${asOf}.${VERSION_HASH}`, forecasts, backtests };
}

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const t0 = Date.now();
    const history = (await client.query('SELECT scope, scope_id, metric, week_start::text, value FROM public.sales_history_for_forecast($1::date, 104)', [asOf])).rows;
    const doc = buildForecast(history, asOf);
    doc.duration_ms = Date.now() - t0;
    const r = (await client.query('SELECT public.store_sales_forecast($1::jsonb) AS r', [JSON.stringify(doc)])).rows[0].r;
    await client.query('COMMIT');
    const seller = doc.backtests.find((b) => b.scope === 'seller' && b.metric === 'revenue' && b.chosen);
    return { ...r, version: doc.model_version, sellerMethod: seller?.method, sellerReason: seller?.detail?.reason };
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
        console.log(r.duplicate ? `✓ ${s.name}: already forecast for ${asOf}`
          : `✓ ${s.name}: ${r.forecasts} forecasts, ${r.backtests} backtests (${r.version}); revenue: ${r.sellerMethod} — ${r.sellerReason}`);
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
  main().catch((e) => { console.error(`❌ forecast-sales.mjs: ${e.message}`); process.exit(1); });
}
