#!/usr/bin/env node
// Weekly job: sales forecast per seller (PDF §21), stored with its backtest evidence.
//
//   node scripts/jobs/forecast-sales.mjs [--as-of=YYYY-MM-DD]
//
// History: sales_history_for_forecast (complete Iranian weeks before as_of; valid completed invoices
// only, GR-08). Scopes: the seller (revenue, net profit, units; 12 weeks ahead), each category
// (revenue, units; 8 weeks), each product (units; 4 weeks, the restock signal). Methods compete on a
// rolling-origin backtest (src/lib/ml/forecast.mjs); the moving average is the fallback. Since 0144 the
// weeks carry calendar flags (Nowruz, the tourist season, paydays, subsidy day; src/lib/ml/calendar.mjs,
// the store's own settings) and calendar_holt competes too; each product's units forecast also gives
// its reorder point (demand over the lead time + the 80% band as safety stock), stored by
// store_reorder_points so pages read one row per product.
// Each seller in its own transaction as app_worker with that seller's claim. Idempotent per
// (seller, as_of): a second run of the same day stores nothing.
import { createHash } from 'node:crypto';
import pg from 'pg';
import { forEachSeller, jobsDatabaseUrl } from '../lib/jobs-db.mjs';
import { isMain } from '../lib/is-main.mjs';
import { defaultAsOf } from './refresh-analytics.mjs';
import { BACKTEST_HORIZON, BACKTEST_ORIGINS, forecastSeries, MA_WEEKS, MIN_FLAG_WEEKS, MIN_NONZERO_WEEKS, MIN_WEEKS, SEASON_WEEKS } from '../../src/lib/ml/forecast.mjs';
import { DEFAULT_CALENDAR, weekFlags } from '../../src/lib/ml/calendar.mjs';

const JOB_SUB = '00000000-0000-0000-0000-00000000a0bc';
export const PLAN = [
  { scope: 'seller', metric: 'revenue', h: 12 }, { scope: 'seller', metric: 'net_profit', h: 12 }, { scope: 'seller', metric: 'units', h: 12 },
  { scope: 'category', metric: 'revenue', h: 8 }, { scope: 'category', metric: 'units', h: 8 },
  { scope: 'product', metric: 'units', h: 4 },
];
const CONFIG = { MA_WEEKS, SEASON_WEEKS, BACKTEST_ORIGINS, BACKTEST_HORIZON, MIN_WEEKS, MIN_NONZERO_WEEKS, MIN_FLAG_WEEKS,
  methods: ['moving_average', 'holt_damped', 'seasonal_ratio', 'calendar_holt'], promote: 'WAPE < 0.98 x moving average and recent WAPE <= baseline', calendar: 'nowruz,tourist_peak,payday,subsidy' };
export const VERSION_HASH = createHash('sha256').update(JSON.stringify(CONFIG)).digest('hex').slice(0, 8);

const addDays = (d, n) => new Date(Date.parse(`${d}T00:00:00Z`) + n * 86_400_000).toISOString().slice(0, 10);
const r2 = (x) => Math.round(x * 100) / 100;
const r4 = (x) => (x == null ? null : Math.round(x * 10000) / 10000);

/**
 * A product's reorder point from its weekly units forecast: demand over the lead time, plus the 80% band over the
 * same days as safety stock; order up to the demand over lead time + one week (the next review) + its safety.
 * Pure (unit-tested).
 */
export function reorderPoint(weeks, leadDays) {
  const over = (days, f) => {
    let left = days, s = 0;
    for (const w of weeks) { const take = Math.min(7, left); if (take <= 0) break; s += f(w) * (take / 7); left -= take; }
    if (left > 0 && weeks.length) s += f(weeks.at(-1)) * (left / 7);   // past the horizon: the last week again
    return s;
  };
  const demand = (w) => w.yhat, band = (w) => Math.max(0, w.hi - w.yhat);
  const leadDemand = over(leadDays, demand), safety = over(leadDays, band);
  const upTo = over(leadDays + 7, demand) + over(leadDays + 7, band);
  return { weekly_demand: r2(weeks[0]?.yhat ?? 0), lead_days: leadDays, lead_demand: r2(leadDemand), safety_stock: r2(safety),
           reorder_point: Math.ceil(leadDemand + safety), order_up_to: Math.ceil(upTo) };
}

/** Pure (unit-tested): weekly history rows -> the document store_sales_forecast takes. calendar: the store's settings. */
export function buildForecast(history, asOf, calendar = DEFAULT_CALENDAR, leadDays = 7) {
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
  const forecasts = [], backtests = [], reorder = [];
  for (const p of PLAN) {
    for (const s of [...series.values()].filter((x) => x.scope === p.scope && x.metric === p.metric)) {
      const order = s.weeks.map((w, i) => [w, s.values[i]]).sort((a, b) => a[0].localeCompare(b[0]));
      const y = order.map((x) => x[1]);
      const lastWeek = order.at(-1)?.[0];
      const flags = lastWeek ? [...order.map((x) => weekFlags(x[0], calendar)), ...Array.from({ length: p.h }, (_, k) => weekFlags(addDays(lastWeek, 7 * (k + 1)), calendar))] : undefined;
      const out = forecastSeries(y, p.h, { nonNegative: p.metric !== 'net_profit', flags });
      const key = { scope: s.scope, scope_id: s.scope_id, metric: s.metric };
      if (out.method === 'none') {
        backtests.push({ ...key, method: 'none', chosen: true, n: 0, detail: { reason: out.reason, weeks: y.length } });
        continue;
      }
      for (const [method, b] of Object.entries(out.backtests)) {
        backtests.push({ ...key, method, chosen: method === out.method, wape: r4(b.wape), mase: r4(b.mase), bias: r4(b.bias), n: b.n ?? 0,
          detail: { recentWape: r4(b.recentWape), ...(b.unavailable ? { unavailable: b.unavailable } : { q80: (b.q80 ?? []).map(r2) }),
                    ...(method === out.method ? { reason: out.reason, params: out.params, weeks: y.length } : {}) } });
      }
      for (const f of out.forecast) {
        forecasts.push({ ...key, week_start: addDays(lastWeek, 7 * f.horizon_weeks), horizon_weeks: f.horizon_weeks, method: out.method,
          yhat: r2(f.yhat), lo: r2(Math.min(f.lo, f.yhat)), hi: r2(Math.max(f.hi, f.yhat)) });
      }
      if (p.scope === 'product' && out.forecast.length) {
        const ahead = out.forecast.map((f, k) => ({ yhat: Math.max(0, f.yhat), hi: Math.max(f.hi, f.yhat), flags: flags[y.length + k] }));
        const events = Object.entries(out.params?.calendar ?? {})
          .filter(([k]) => ahead.some((w) => (w.flags?.[k] ?? 0) > 0)).map(([k, v]) => ({ flag: k, effect: v.effect, weeks: v.weeks }));
        reorder.push({ product_id: s.scope_id, method: out.method, ...reorderPoint(ahead, leadDays), events });
      }
    }
  }
  return { as_of: asOf, model_version: `${asOf}.${VERSION_HASH}`, forecasts, backtests, reorder };
}

async function runSeller(client, sellerId, asOf) {
  await client.query('BEGIN');
  try {
    await client.query('SET LOCAL ROLE app_worker');
    await client.query("SELECT set_config('request.jwt.claims', $1, true)", [JSON.stringify({ sub: JOB_SUB, role: 'authenticated', seller_id: sellerId })]);
    const t0 = Date.now();
    const history = (await client.query('SELECT scope, scope_id, metric, week_start::text, value FROM public.sales_history_for_forecast($1::date, 104)', [asOf])).rows;
    const cal = (await client.query('SELECT public.forecast_calendar_settings() AS c')).rows[0].c;
    const doc = buildForecast(history, asOf, { touristMonths: cal.tourist_months, paydayFromDay: cal.payday_from_day, subsidyDay: cal.subsidy_day }, cal.lead_days);
    doc.duration_ms = Date.now() - t0;
    const { reorder, ...forecastDoc } = doc;
    const r = (await client.query('SELECT public.store_sales_forecast($1::jsonb) AS r', [JSON.stringify(forecastDoc)])).rows[0].r;
    // reorder points: the latest per product, also on a re-run of the same day (they follow today's stock)
    const rp = (await client.query('SELECT public.store_reorder_points($1::jsonb) AS r', [JSON.stringify({ as_of: asOf, model_version: doc.model_version, rows: reorder })])).rows[0].r;
    await client.query('COMMIT');
    const seller = doc.backtests.find((b) => b.scope === 'seller' && b.metric === 'revenue' && b.chosen);
    return { ...r, reorderPoints: rp.stored, version: doc.model_version, sellerMethod: seller?.method, sellerReason: seller?.detail?.reason };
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
    await forEachSeller(client, async (c, s) => {
      try {
        const r = await runSeller(c, s.id, asOf);
        console.log(r.duplicate ? `✓ ${s.name}: already forecast for ${asOf}`
          : `✓ ${s.name}: ${r.forecasts} forecasts, ${r.backtests} backtests, ${r.reorderPoints} reorder points (${r.version}); revenue: ${r.sellerMethod} — ${r.sellerReason}`);
      } catch (e) {
        failed++;
        console.error(`✗ ${s.name}: ${e.message}`);
      }
    });
  } finally {
    await client.end();
  }
  if (failed) process.exit(1);
}

if (isMain(import.meta.url)) {
  main().catch((e) => { console.error(`❌ forecast-sales.mjs: ${e.message}`); process.exit(1); });
}
