import type { PoolClient } from 'pg';

/** Uplift analysis and self-correction (migration 0036, PDF §15, §21). Statistics and gates live in SQL. */
export const DIMENSIONS = ['overall', 'objective', 'segment', 'incentive', 'channel', 'churn_band', 'objective_segment'] as const;
export type Dimension = (typeof DIMENSIONS)[number];
export const DIMENSION_FA: Record<Dimension, string> = {
  overall: 'کل', objective: 'هدف کمپین', segment: 'سگمنت', incentive: 'مشوق', channel: 'کانال', churn_band: 'ریسک ریزش (مدل)', objective_segment: 'هدف × سگمنت',
};
export const VERDICT_FA: Record<string, string> = {
  profitable: 'سودآور (معنادار)', unprofitable: 'زیان‌ده (معنادار)', uncertain: 'نامعلوم', insufficient: 'نمونه کم',
};
export const STRATUM_FA: Record<string, string> = {
  all: 'همه کمپین‌ها', winback: 'بازگشت', cross_sell: 'فروش مکمل', clearance: 'تخلیه موجودی', retention: 'نگهداشت', onboarding: 'خوشامد', replenishment: 'خرید دوباره', cart_recovery: 'سبد نیمه‌کاره', inquiry_conversion: 'پیگیری استعلام',
  none: 'بدون مشوق', discount: 'تخفیف', wallet_credit: 'شارژ کیف پول', gift: 'هدیه', with_incentive: 'با مشوق',
  VIP: 'ویژه (VIP)', Opportunity: 'فرصت رشد', 'At Risk': 'در معرض ریزش', Churned: 'ریزش‌کرده', New: 'تازه‌وارد',
  sms: 'پیامک', email: 'ایمیل', push: 'اعلان', high: 'ریسک بالا', medium: 'ریسک متوسط', low: 'ریسک پایین', unknown: 'بدون پیش‌بینی',
};
export const stratumFa = (s: string) => s.split(' / ').map((x) => STRATUM_FA[x] ?? x).join(' × ');

export const getUplift = async (db: PoolClient, asOf: string, dimension: Dimension) =>
  (await db.query('SELECT * FROM public.uplift_analysis($1::date, $2)', [asOf, dimension])).rows;
export const getExpectationVsRealized = async (db: PoolClient, asOf: string) =>
  (await db.query('SELECT * FROM public.expectation_vs_realized($1::date)', [asOf])).rows;
export const getCorrections = async (db: PoolClient) =>
  (await db.query(`SELECT id, as_of::text, kind, stratum, current_value::float8 AS current_value, proposed_value::float8 AS proposed_value, evidence,
                          status, valid_until::text, decision_note, decided_at, created_at
                     FROM public.uplift_corrections ORDER BY created_at DESC LIMIT 50`)).rows;
export async function decideCorrection(db: PoolClient, id: string, approve: boolean, note: string | null) {
  return (await db.query('SELECT public.decide_correction($1, $2, $3) AS r', [id, approve, note])).rows[0].r;
}

/** Global holdout (migration 0043): total effect of all marketing vs a stable random share that gets none. */
export interface HoldoutEffect {
  status: 'off' | 'too_early' | 'insufficient' | 'measured';
  holdout_pct: number; since?: string; days_observed?: number; min_days?: number;
  holdout?: number; marketed?: number; conv_holdout?: number; conv_marketed?: number;
  uplift_pp?: number; uplift_pp_lo?: number; uplift_pp_hi?: number;
  message_cost_per_marketed?: number; net_per_marketed?: number; net_lo?: number; net_hi?: number;
  total_incremental_net?: number; verdict?: string;
}

export async function getHoldoutEffect(db: PoolClient, asOf: string, days = 30): Promise<HoldoutEffect> {
  return (await db.query('SELECT public.global_holdout_effect($1::date, $2) AS r', [asOf, days])).rows[0].r;
}

/** Owner: the share of customers held out of all marketing (0 = off). The start date is kept by the database. */
export async function setHoldoutPct(db: PoolClient, pct: number) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET global_holdout_pct = $1', [pct]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد.');
}
