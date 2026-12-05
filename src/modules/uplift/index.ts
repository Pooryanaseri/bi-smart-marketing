import type { PoolClient } from 'pg';
import { TYPE_LABEL } from '../suggestions/index.ts';
import { toman } from '../../lib/explain.mjs';

/** Uplift analysis and self-correction (migration 0036, PDF §15, §21). Statistics and gates live in SQL. */
export const DIMENSIONS = ['overall', 'objective', 'segment', 'incentive', 'channel', 'churn_band', 'objective_segment'] as const;
export type Dimension = (typeof DIMENSIONS)[number];
export const DIMENSION_FA: Record<Dimension, string> = {
  overall: 'کل', objective: 'هدف کمپین', segment: 'گروه', incentive: 'مشوق', channel: 'کانال', churn_band: 'ریسک رفتن مشتری (مدل)', objective_segment: 'هدف × گروه',
};
export const VERDICT_FA: Record<string, string> = {
  profitable: 'سودآور (معنادار)', unprofitable: 'زیان‌ده (معنادار)', uncertain: 'نامعلوم', insufficient: 'نمونه کم',
};
export const STRATUM_FA: Record<string, string> = {
  all: 'همه کمپین‌ها', winback: 'بازگشت', cross_sell: 'فروش مکمل', clearance: 'تخلیه موجودی', retention: 'نگهداشت', onboarding: 'خوشامد', replenishment: 'خرید دوباره', cart_recovery: 'سبد نیمه‌کاره', inquiry_conversion: 'پیگیری استعلام', new_arrivals: 'کالای تازه برای مشتریان ویژه',
  none: 'بدون مشوق', discount: 'تخفیف', wallet_credit: 'اعتبار خرید', gift: 'هدیه', with_incentive: 'با مشوق',
  VIP: 'مشتری ویژه', Opportunity: 'فرصت رشد', 'At Risk': 'در حال رفتن', Churned: 'رفته', New: 'تازه‌وارد',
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

/** Describes the 30-day report used by the assistant and the decision page. */
export function describeMarketingEffect(effect: HoldoutEffect): string {
  const fa = (value: number) => value.toLocaleString('fa-IR');
  if (effect.status === 'off') return 'گروه مقایسه بازاریابی فعال نیست. برای برآورد سود اضافه باید نتیجه مشتریان دو گروه را مقایسه کنیم.';
  if (effect.status === 'too_early') return `از شروع مقایسه ${fa(effect.days_observed ?? 0)} روز گذشته است. نخستین ارزیابی به دست‌کم ${fa(effect.min_days ?? 7)} روز مشاهده نیاز دارد.`;
  if (effect.status === 'insufficient') return `برای سنجش اثر، هر گروه به دست‌کم ۲۰۰ مشتری و ۱۰ خریدار نیاز دارد. اکنون گروه بازاریابی ${fa(effect.marketed ?? 0)} و گروه مقایسه ${fa(effect.holdout ?? 0)} مشتری دارد.`;
  if (effect.total_incremental_net == null || effect.net_lo == null || effect.net_hi == null)
    return 'اطلاعات سود و بازه اطمینان برای تفسیر اثر بازاریابی کامل نیست.';
  const verdict = effect.verdict === 'profitable' ? 'نتیجه به نفع افزایش سود است.'
    : effect.verdict === 'unprofitable' ? 'نتیجه نشان می‌دهد بازاریابی سود را کاهش داده است.'
    : 'هنوز جهت اثر بر سود روشن نیست.';
  return `${verdict} در بازه بررسی (حداکثر ۳۰ روز)، تغییر برآوردی سود کل پس از کسر هزینه برآوردی پیام‌ها ${toman(effect.total_incremental_net)} است. بازه اطمینان تقریبی ۹۵٪ برای تغییر سود به‌ازای هر مشتری گروه بازاریابی از ${toman(effect.net_lo)} تا ${toman(effect.net_hi)} است.`;
}

export async function getHoldoutEffect(db: PoolClient, asOf: string, days = 30): Promise<HoldoutEffect> {
  return (await db.query('SELECT public.global_holdout_effect($1::date, $2) AS r', [asOf, days])).rows[0].r;
}

/** Owner: the share of customers held out of all marketing (0 = off). The start date is kept by the database. */
export async function setHoldoutPct(db: PoolClient, pct: number) {
  const { rowCount } = await db.query('UPDATE public.messaging_settings SET global_holdout_pct = $1', [pct]);
  if (!rowCount) throw new Error('تنظیمات پیام‌رسانی این فروشگاه یافت نشد.');
}

/** Measured incremental net profit per kind of action (migration 0107). */
export interface ScoreRow {
  kind: string; campaigns: number; measured: number; positive: number; not_positive: number; too_small: number;
  incremental_net_profit: number | null; low_95: number | null; high_95: number | null; cost: number; treated: number;
  verdict: 'pays' | 'loses' | 'unclear' | 'not_measured'; enabled: boolean; switch_note: string | null;
}

export async function getScoreboard(db: PoolClient, days = 365): Promise<ScoreRow[]> {
  return (await db.query(`SELECT kind, campaigns, measured, positive, not_positive, too_small,
      incremental_net_profit::float8 AS incremental_net_profit, low_95::float8 AS low_95, high_95::float8 AS high_95, cost::float8 AS cost,
      treated, verdict, enabled, switch_note FROM public.action_scoreboard($1)`, [days])).rows;
}

export function actionKindName(kind: string) {
  if (kind.startsWith('manual_')) return 'کمپین دستی (' + stratumFa(kind.slice(7)) + ')';
  return TYPE_LABEL[kind] ?? kind;
}

export function repeatCampaignSummary(rows: ScoreRow[]): string {
  const eligible = rows.filter(row => row.enabled && row.verdict === 'pays' && row.low_95 != null && row.low_95 > 0);
  eligible.sort((a,b) => (b.low_95 ?? 0) - (a.low_95 ?? 0) || a.kind.localeCompare(b.kind));
  if (!eligible.length) {
    if (rows.some(row => !row.enabled && row.verdict === 'pays'))
      return 'در کارنامه ۳۶۵ روز اخیر، اقدام‌های دارای شواهد سودآوری خاموش‌اند. برای بررسی علت توقف، کارنامه را باز کنید.';
    if (!rows.some(row => row.positive + row.not_positive > 0))
      return 'در کارنامه ۳۶۵ روز اخیر هنوز کمپینی با نمونه کافی برای پیشنهاد تکرار وجود ندارد.';
    return 'در کارنامه ۳۶۵ روز اخیر، شواهد کافی برای پیشنهاد تکرار یک نوع اقدام فعال وجود ندارد.';
  }
  const lines = eligible.slice(0,3).map(row =>
    actionKindName(row.kind) + ' (' + (row.positive + row.not_positive).toLocaleString('fa-IR') +
    ' کمپین سنجیده، حد پایین برآورد سود اضافه ' + toman(row.low_95) + ')');
  return 'گزینه‌های بررسی برای تکرار بر اساس کارنامه ۳۶۵ روز اخیر، به ترتیب حد پایین سود اضافه در کمپین‌های گذشته: ' + lines.join('، ') + '.';
}

interface CampaignEfficiency {
  kind: string; campaigns: number; cost: number; lower_per_toman: number;
}

export async function getCampaignEfficiency(db: PoolClient): Promise<CampaignEfficiency[]> {
  // Use only measured outcomes on both sides of the ratio. An absent legacy cost is unknown.
  return (await db.query<CampaignEfficiency>(`
    WITH outcomes AS (
      SELECT coalesce((SELECT mode() WITHIN GROUP (ORDER BY s.suggestion_type)
                         FROM public.smart_suggestions s WHERE s.seller_id=c.seller_id AND s.campaign_id=c.id),
                      'manual_' || c.objective) AS kind, o.evidence
      FROM public.campaigns c JOIN public.action_outcome_logs o
        ON o.seller_id=c.seller_id AND o.action_id=c.id AND o.action_type='campaign'
      WHERE c.seller_id=app.current_seller_id() AND c.created_at>=now()-interval '365 days'
        AND c.status NOT IN ('rejected','draft','pending_approval') AND o.outcome IN ('positive','not_positive')
    ), totals AS (
      SELECT kind,count(*)::int AS campaigns,
        sum((evidence->>'message_cost')::numeric+(evidence->>'wallet_cost')::numeric) AS cost,
        sum((evidence->'delta_net_profit_95'->>0)::numeric) AS lower_profit
      FROM outcomes GROUP BY kind
      HAVING bool_and(coalesce(jsonb_typeof(evidence->'message_cost')='number'
        AND jsonb_typeof(evidence->'wallet_cost')='number'
        AND jsonb_typeof(evidence->'delta_net_profit_95'->0)='number',false))
    )
    SELECT t.kind,campaigns,cost::float8 AS cost,(lower_profit/nullif(cost,0))::float8 AS lower_per_toman
    FROM totals t LEFT JOIN public.action_kind_switches k ON k.seller_id=app.current_seller_id() AND k.kind=t.kind
    WHERE coalesce(k.enabled,true) AND cost>0 AND lower_profit>0
    ORDER BY lower_profit/nullif(cost,0) DESC,t.kind LIMIT 3`)).rows;
}

export function campaignEfficiencySummary(rows: CampaignEfficiency[]) {
  if (!rows.length) return 'در ۳۶۵ روز اخیر، برای مقایسه بازده هزینه، نوع کمپین فعالی با هزینه مثبت و کامل و حد پایین سود مثبت پیدا نشد.';
  const lines = rows.map(row => actionKindName(row.kind) + ' (' + row.campaigns.toLocaleString('fa-IR') +
    ' کمپین، هزینه پیام و کیف پول ' + toman(row.cost) + '، حد پایین سود اضافه به‌ازای هر تومان هزینه ' +
    row.lower_per_toman.toLocaleString('fa-IR',{maximumSignificantDigits:3}) + ' تومان)');
  return 'مقایسه بازده هزینه کمپین‌های سنجیده‌شده در ۳۶۵ روز اخیر: ' + lines.join('، ') +
    '. برای تعیین بودجه اجرای بعدی، تعداد مخاطبان و هزینه پیام و مشوق آن را جداگانه محاسبه کنید.';
}

export const SCORE_VERDICT_FA: Record<ScoreRow['verdict'], string> = {
  pays: 'سود داده', loses: 'سود نداده', unclear: 'هنوز معلوم نیست', not_measured: 'سنجیده نشده',
};

/** Owner: switch a kind of action off (a reason is required) or on again; the function checks the role. */
export async function setActionKind(db: PoolClient, kind: string, enabled: boolean, note: string | null) {
  await db.query('SELECT public.set_action_kind($1, $2, $3)', [kind, enabled, note]);
}
