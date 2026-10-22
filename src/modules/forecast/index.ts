import type { PoolClient } from 'pg';

/** Sales forecast, seasonality and event effect (migration 0034, PDF §6, §21). The job writes; this module reads. */
export type Scope = 'seller' | 'category' | 'product';
export type Metric = 'revenue' | 'net_profit' | 'units';
export const METHOD_FA: Record<string, string> = {
  moving_average: 'میانگین متحرک ۴ هفته (مبنا)', holt_damped: 'روند هولت میرا', seasonal_ratio: 'نسبت فصلی سال قبل', none: 'بدون پیش‌بینی (داده کم)',
};
export const SEASON_FA: Record<string, string> = { spring: 'بهار', summer: 'تابستان', autumn: 'پاییز', winter: 'زمستان' };
export const SIGNAL_FA: Record<string, string> = { expected_shortfall: 'کمبود مورد انتظار', band_risk: 'ریسک کمبود (حد بالای بازه)', covered: 'کافی' };

export interface ForecastRow { scope: Scope; scope_id: string | null; metric: Metric; week_start: string; horizon_weeks: number; method: string; yhat: number; lo: number; hi: number }
export interface BacktestRow { scope: Scope; scope_id: string | null; metric: Metric; method: string; chosen: boolean; wape: number | null; mase: number | null; bias: number | null; n: number; detail: Record<string, unknown> }

/** The latest forecast run on or before as_of: forecasts and the backtest evidence. */
export async function getLatestForecast(db: PoolClient, asOf: string, scope?: Scope) {
  const run = (await db.query('SELECT max(as_of)::text AS as_of, max(model_version) AS version FROM public.sales_forecast_backtests WHERE as_of = (SELECT max(as_of) FROM public.sales_forecast_backtests WHERE as_of <= $1::date)', [asOf])).rows[0];
  if (!run?.as_of) return null;
  const forecasts: ForecastRow[] = (await db.query(
    `SELECT scope, scope_id, metric, week_start::text, horizon_weeks, method, yhat::float8 AS yhat, lo::float8 AS lo, hi::float8 AS hi
       FROM public.sales_forecasts WHERE as_of = $1::date AND ($2::text IS NULL OR scope = $2) ORDER BY scope, scope_id, metric, week_start`, [run.as_of, scope ?? null])).rows;
  const backtests: BacktestRow[] = (await db.query(
    `SELECT scope, scope_id, metric, method, chosen, wape::float8 AS wape, mase::float8 AS mase, bias::float8 AS bias, n, detail
       FROM public.sales_forecast_backtests WHERE as_of = $1::date AND ($2::text IS NULL OR scope = $2) ORDER BY scope, scope_id, metric, method`, [run.as_of, scope ?? null])).rows;
  return { as_of: run.as_of as string, model_version: run.version as string, forecasts, backtests };
}

/** Weekly actuals of one scope / metric (for the chart). */
export async function getWeekly(db: PoolClient, asOf: string, scope: Scope, metric: Metric, weeks = 26, scopeId: string | null = null) {
  // the whole store: only that series (sales_weekly computes every category and product too; migration 0077)
  if (scope === 'seller' && scopeId === null) {
    return (await db.query('SELECT week_start::text, value::float8 AS value FROM public.sales_weekly_store($1::date, $2, $3)',
      [asOf, weeks, metric])).rows as { week_start: string; value: number }[];
  }
  return (await db.query(
    `SELECT week_start::text, value::float8 AS value FROM public.sales_weekly($1::date, $2)
      WHERE scope = $3 AND metric = $4 AND scope_id IS NOT DISTINCT FROM $5::uuid ORDER BY week_start`, [asOf, weeks, scope, metric, scopeId])).rows as { week_start: string; value: number }[];
}

export async function getNames(db: PoolClient) {
  const c = (await db.query('SELECT id, name FROM public.product_categories')).rows;
  const p = (await db.query('SELECT id, sku, name FROM public.products')).rows;
  return { categories: Object.fromEntries(c.map((x) => [x.id, x.name])), products: Object.fromEntries(p.map((x) => [x.id, `${x.name} (${x.sku})`])) } as
    { categories: Record<string, string>; products: Record<string, string> };
}

export const getRestockSignals = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.forecast_restock_signals($1::date)', [asOf])).rows;
export const getSeasonalProfile = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.seasonal_profile($1::date)', [asOf])).rows;
export const getEventEffect = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.event_effect($1::date)', [asOf])).rows;
export const getForecastAccuracy = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.sales_forecast_accuracy($1::date)', [asOf])).rows;

/** Persian wording of why a method was chosen, from the stored numbers. */
export function choiceFa(chosen: BacktestRow, all: BacktestRow[]): string {
  if (chosen.method === 'none') return 'داده کافی نیست (دست‌کم ۱۶ هفته و ۸ هفته با فروش لازم است)؛ پیش‌بینی ساخته نشد.';
  const ma = all.find((b) => b.method === 'moving_average');
  const pct = (x: number | null | undefined) => (x == null ? '—' : `${Math.round(x * 100).toLocaleString('fa-IR')}٪`);
  if (chosen.method === 'moving_average') {
    const best = all.filter((b) => b.method !== 'moving_average' && b.wape != null).sort((a, b) => (a.wape ?? 9) - (b.wape ?? 9))[0];
    return best ? `هیچ روشی دست‌کم ۲٪ بهتر از میانگین متحرک نبود (بهترین: ${METHOD_FA[best.method]} با خطای ${pct(best.wape)} در برابر ${pct(ma?.wape)}).` : 'روش مبنا.';
  }
  return `${METHOD_FA[chosen.method]} در آزمون گذشته خطای ${pct(chosen.wape)} داشت در برابر ${pct(ma?.wape)} میانگین متحرک.`;
}
