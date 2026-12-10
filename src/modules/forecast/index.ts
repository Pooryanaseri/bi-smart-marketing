import type { PoolClient } from 'pg';

/** Sales forecast, seasonality and event effect (migration 0034, PDF §6, §21). The job writes; this module reads. */
export type Scope = 'seller' | 'category' | 'product';
export type Metric = 'revenue' | 'net_profit' | 'units';
export const METHOD_FA: Record<string, string> = {
  moving_average: 'میانگین متحرک ۴ هفته (مبنا)', holt_damped: 'روند هولت میرا', seasonal_ratio: 'نسبت فصلی سال قبل',
  calendar_holt: 'روند هولت + اثر مناسبت‌ها (نوروز، فصل گردشگری، حقوق)', none: 'بدون پیش‌بینی (داده کم)',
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

/** The latest reorder point per product (0144), as the weekly forecast job stored it: one row each, nothing recomputed. */
export interface ReorderPoint {
  product_id: string; sku: string; product_name: string; as_of: string; method: string; weekly_demand: number; lead_days: number;
  lead_demand: number; safety_stock: number; reorder_point: number; order_up_to: number; on_hand: number | null; order_qty: number | null;
  evidence: { calendar_effects: { flag: string; effect: number; weeks: number }[] };
}
export const getReorderPoints = async (db: PoolClient): Promise<ReorderPoint[]> =>
  (await db.query(`SELECT r.product_id, p.sku, p.name AS product_name, r.as_of::text, r.method, r.weekly_demand::float8 AS weekly_demand, r.lead_days,
      r.lead_demand::float8 AS lead_demand, r.safety_stock::float8 AS safety_stock, r.reorder_point, r.order_up_to, r.on_hand, r.order_qty, r.evidence
     FROM public.product_reorder_points r JOIN public.products p ON p.seller_id = r.seller_id AND p.id = r.product_id
    ORDER BY (r.order_qty > 0) DESC NULLS LAST, r.order_qty DESC NULLS LAST, p.sku`)).rows;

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
  const peers = all.filter(b => b.scope === chosen.scope && b.scope_id === chosen.scope_id && b.metric === chosen.metric);
  const ma = peers.find((b) => b.method === 'moving_average');
  const pct = (x: number | null | undefined) => (x == null ? '—' : `${Math.round(x * 100).toLocaleString('fa-IR')}٪`);
  if (chosen.method === 'moving_average') {
    const best = peers.filter((b) => b.method !== 'moving_average' && b.wape != null).sort((a, b) => (a.wape ?? 9) - (b.wape ?? 9))[0];
    const recent = (row: BacktestRow) => typeof row.detail?.recentWape === 'number' ? pct(row.detail.recentWape) : 'ثبت نشده';
    if (best) return `روش مبنا حفظ شد. خطای کل و اخیر میانگین متحرک: ${pct(chosen.wape)} و ${recent(chosen)}. برای ${METHOD_FA[best.method]}: ${pct(best.wape)} و ${recent(best)}. انتخاب روش جایگزین به بهبود خطای کل و بدتر نشدن خطای اخیر وابسته است.`;
    return 'روش مبنا.';
  }
  return `${METHOD_FA[chosen.method]} در آزمون گذشته خطای ${pct(chosen.wape)} داشت در برابر ${pct(ma?.wape)} میانگین متحرک.`;
}

/** What to buy this week, and when buying ahead pays (migration 0109). Nothing is ordered. */
export interface BuyLine {
  product_id: string; sku: string; product_name: string; on_hand: number; weekly_demand: number; demand_source: 'forecast' | 'velocity';
  cover_weeks: number | null; need_qty: number; ahead_qty: number; ahead_months: number; unit_cost: number; cash_needed: number;
  expected_saving: number; in_cash_limit: boolean; reason: 'need' | 'buy_ahead' | 'need_and_ahead';
  evidence: { monthly_price_rise: number | null; holding_cost_month: number | null; no_ahead_reason: string | null; cover_days: number; lead_days: number };
}

export async function getBuyPlan(db: PoolClient, asOf: string, cash: number | null): Promise<BuyLine[]> {
  return (await db.query(`SELECT product_id, sku, product_name, on_hand, weekly_demand::float8 AS weekly_demand, demand_source,
      cover_weeks::float8 AS cover_weeks, need_qty, ahead_qty, ahead_months, unit_cost::float8 AS unit_cost, cash_needed::float8 AS cash_needed,
      expected_saving::float8 AS expected_saving, in_cash_limit, reason, evidence FROM public.buy_plan($1::date, $2)`, [asOf, cash])).rows;
}

export const NO_AHEAD_FA: Record<string, string> = {
  holding_cost_not_entered: 'هزینه نگهداری موجودی در تنظیمات وارد نشده؛ بدون آن خرید جلوتر سنجیده نمی‌شود',
  no_price_index: 'شاخص قیمت فروشگاه هنوز تغییری نشان نمی‌دهد',
  demand_falling: 'فروش رو به کاهش است', slow_seller: 'کم‌فروش است',
  prices_not_rising_faster_than_holding: 'قیمت‌ها تندتر از هزینه نگهداری بالا نمی‌روند',
};

/** 0197: sales lost to empty shelves in 90 days (products whose stock is tracked). */
export interface StockoutItem { product: string; sku: string; out_days: number; in_days: number; velocity: number; unit_profit: number; lost: number; out_now: boolean; last_out: string | null }
export interface StockoutReport { as_of: string; lost_90: number; products: number; out_now: number; rule: string; items: StockoutItem[] }
export async function getStockoutReport(db: PoolClient, asOf: string): Promise<StockoutReport> {
  return (await db.query('SELECT public.stockout_report($1::date) AS r', [asOf])).rows[0].r;
}
