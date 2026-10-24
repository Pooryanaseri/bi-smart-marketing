import type { PoolClient } from 'pg';
import { faDec, faInt, faPct, faTomanCompact } from '@/lib/format';

/**
 * The insight cycle (migration 0112): data → analysis → insight → decision → value, for each analysis that can call
 * for an action. The nightly worker writes the findings; safe actions run by themselves, the rest wait for the owner.
 */
export type Feature = 'pricing' | 'dead_stock' | 'product_pnl' | 'scoreboard' | 'buy_plan' | 'credit' | 'competitors';
export type InsightAction = 'set_price' | 'markdown' | 'pause_reorder' | 'pause_action_kind' | 'buy_list' | 'cash_only' | 'review_competitors';

export interface Insight {
  id: string; feature: Feature; action: InsightAction; automation: 'auto' | 'approval' | 'info';
  subject_type: string; subject_id: string | null; subject_key: string; subject_name: string | null; finding: string;
  data: Record<string, unknown>; analysis: Record<string, unknown>; proposal: Record<string, unknown>;
  expected_value: number | null; value_basis: 'per_month' | 'once' | null;
  status: 'open' | 'done' | 'rejected' | 'expired' | 'undone'; first_seen: string; last_seen: string;
  decided_by: string | null; decided_at: string | null; decision_note: string | null; executed_at: string | null;
  execution: Record<string, unknown> | null; measured_value: number | null; measured_at: string | null; measurement: Record<string, unknown> | null;
}

/** The five steps of each feature, in the owner's words. `link` is where its analysis lives. */
export const FEATURE_FA: Record<Feature | 'customers', { title: string; data: string; analysis: string; decision: string; value: string; link: string }> = {
  customers: { title: 'مشتری‌ها (سگمنت، ریزش، کمپین)', link: '/uplift', data: 'فاکتورهای معتبر، رضایت پیام، پاسخ به کمپین‌ها',
    analysis: 'RFM، احتمال ریزش، مدل اثر پیام', decision: 'پیشنهادهای کم‌ریسک خودکار؛ تخفیف و پیام انبوه با تأیید شما',
    value: 'سود خالص افزایشی در برابر گروه کنترل' },
  pricing: { title: 'قیمت‌گذاری', link: '/pricing#rise-h', data: 'فروش ۳۶۵ روز، قیمت خرید امروز، قیمت رقبا',
    analysis: 'واکنش فروش هر کالا به قیمت', decision: 'تغییر قیمت با تأیید شما', value: 'سود روزانه ۲۸ روز پیش و پس، در برابر بقیه کالاها' },
  dead_stock: { title: 'کالای راکد', link: '/pricing', data: 'موجودی، روزهای بی‌فروش، واکنش به تخفیف',
    analysis: 'برنامه تخفیف پله‌ای فقط با سود خالص افزایشی مثبت', decision: 'قیمت پله اول با تأیید شما', value: 'مانند قیمت‌گذاری' },
  product_pnl: { title: 'سود واقعی کالا', link: '/pricing#pnl-h', data: 'فروش، تخفیف، مرجوعی، موجودی، قیمت خرید امروز',
    analysis: 'سود پس از همه هزینه‌ها', decision: 'توقف خرید دوباره با تأیید شما', value: 'زیانی که دیگر تکرار نمی‌شود (برآورد)' },
  scoreboard: { title: 'کارنامه اقدام‌ها', link: '/uplift#score-h', data: 'نتیجه سنجیده کمپین‌ها با گروه کنترل',
    analysis: 'جمع سود افزایشی هر نوع اقدام', decision: 'نوع زیان‌ده خودکار خاموش می‌شود (برگشت‌پذیر)', value: 'پیشنهادهای زیان‌ده که ارسال نشد' },
  buy_plan: { title: 'خرید کالا', link: '/forecast#buy-h', data: 'پیش‌بینی فروش، موجودی، شاخص قیمت فروشگاه',
    analysis: 'نیاز تا پوشش + زمان رسیدن؛ خرید جلوتر وقتی تورم از هزینه نگهداری بیشتر است',
    decision: 'فهرست خرید هفته خودکار آماده می‌شود (سفارش و پرداخت با شما)', value: 'صرفه‌جویی خرید جلوتر (برآورد)' },
  credit: { title: 'نسیه و چک', link: '/accounting?tab=reports#credit-h', data: 'دفاتر: طلب مشتری‌ها و چک‌های دریافتی',
    analysis: 'ارزشی که انتظار با تورم ماهانه از بین می‌برد', decision: 'فقط نقدی با تأیید شما', value: 'کاهش هزینه نسیه ۶۰ روز بعد' },
  competitors: { title: 'رقبا', link: '/competitors', data: 'قیمت کالاهای رقبا', analysis: 'تغییر یا فاصله قیمت',
    decision: 'یادداشت بررسی؛ قیمت فقط از مسیر قیمت‌گذاری عوض می‌شود', value: '—' },
};

export const FINDING_FA: Record<string, string> = {
  raise_pays: 'افزایش قیمت سود خالص را بالا می‌برد', below_cost: 'قیمت فروش زیر قیمت خرید امروز', plan: 'تخفیف پله‌ای سودآور است',
  loss: 'پس از همه هزینه‌ها زیان می‌دهد', loses: 'با گروه کنترل سود نداده است', need: 'کالاهایی که این هفته باید خرید',
  credit_costs_more: 'هزینه نسیه‌اش از سودش بیشتر است', bounced: 'چک برگشتی داشته است', price_alerts: 'تغییر یا فاصله قیمت رقبا',
};

export const STATUS_FA: Record<Insight['status'], string> = {
  open: 'باز', done: 'انجام شد', rejected: 'رد شد', expired: 'دیگر صادق نیست', undone: 'برگشت داده شد',
};

const num = (v: unknown) => (v == null ? null : Number(v));

/** What the action does, in one line. */
export function actionText(i: Insight): string {
  switch (i.action) {
    case 'set_price': return `قیمت از ${faTomanCompact(num(i.data.price))} به ${faTomanCompact(num(i.proposal.new_price))}`;
    case 'markdown': return `قیمت پله اول: ${faTomanCompact(num(i.proposal.new_price))} (${faDec(num(i.proposal.depth_pct))}٪ تخفیف)`;
    case 'pause_reorder': return 'دیگر در برنامه خرید نیاید';
    case 'pause_action_kind': return 'این نوع اقدام خاموش شود';
    case 'buy_list': return `فهرست خرید ${faInt(num(i.data.products))} کالا، ${faTomanCompact(num(i.data.cash_needed))}`;
    case 'cash_only': return 'فروش نسیه به او فقط با ثبت خود مالک';
    default: return 'بررسی کنید';
  }
}

/** The numbers behind the finding, in one line (GR-09). */
export function evidenceText(i: Insight): string {
  const d = i.data;
  switch (i.feature) {
    case 'pricing': return [`هزینه ${faTomanCompact(num(d.cost))}`, `فروش هفتگی ${faDec(num(d.weekly_units))}`,
      d.competitor_median != null ? `میانه رقبا ${faTomanCompact(num(d.competitor_median))}` : null,
      i.proposal.worst_case_np_per_week != null ? `بدترین حالت هفتگی ${faTomanCompact(num(i.proposal.worst_case_np_per_week))}` : null]
      .filter(Boolean).join(' · ');
    case 'dead_stock': return `موجودی ${faInt(num(d.on_hand))} · هزینه ${faTomanCompact(num(d.cost))}`;
    case 'product_pnl': return `سود ثبت‌شده ${faTomanCompact(num(d.net_profit))} − مرجوعی ${faTomanCompact(num(d.return_costs))} − نگهداری ${faTomanCompact(num(d.holding_cost))} − گرانی خرید ${faTomanCompact(num(d.replacement_gap))} = ${faTomanCompact(num(d.profit_after_all))} (۹۰ روز)`;
    case 'scoreboard': return `${faInt(num(d.measured))} کمپین سنجیده، ${faInt(num(d.positive))} مثبت · سود افزایشی ${faTomanCompact(num(d.incremental_net_profit))} (بازه ${faTomanCompact(num(d.low_95))} تا ${faTomanCompact(num(d.high_95))})`;
    case 'buy_plan': return `${faInt(num(d.products))} کالا`;
    case 'credit': return [`طلب ${faTomanCompact(num(d.receivable))}`, num(d.open_cheques_amount) ? `چک باز ${faTomanCompact(num(d.open_cheques_amount))}` : null,
      num(d.bounced_cheques) ? `${faInt(num(d.bounced_cheques))} چک برگشتی` : null, `سود ۳۶۵ روز ${faTomanCompact(num(d.profit_365))}`,
      `هزینه انتظار ${faTomanCompact(num(d.total_cost))}`, d.monthly_rate != null ? `تورم ماهانه ${faPct(num(d.monthly_rate))}` : null].filter(Boolean).join(' · ');
    case 'competitors': return `${faInt(num(d.alerts))} هشدار`;
  }
}

export function valueText(v: number | null, basis: string | null): string {
  if (v == null) return '—';
  return `${faTomanCompact(v)}${basis === 'per_month' ? ' در ماه' : ''}`;
}

const COLS = `id, feature, action, automation, subject_type, subject_id, subject_key, subject_name, finding, data, analysis, proposal,
  expected_value::float8 AS expected_value, value_basis, status, first_seen::text, last_seen::text, decided_by, decided_at::text, decision_note,
  executed_at::text, execution, measured_value::float8 AS measured_value, measured_at::text, measurement`;

export async function getOpenInsights(db: PoolClient): Promise<Insight[]> {
  return (await db.query(`SELECT ${COLS} FROM public.insights WHERE status = 'open'
    ORDER BY (automation = 'approval') DESC, expected_value DESC NULLS LAST, created_at`)).rows;
}

export async function getRecentInsights(db: PoolClient, limit = 40): Promise<Insight[]> {
  // decisions only: a finding that expired was never decided and its expected value never claimed
  return (await db.query(`SELECT ${COLS} FROM public.insights WHERE status IN ('done', 'rejected', 'undone')
    ORDER BY coalesce(executed_at, decided_at, created_at) DESC LIMIT $1`, [limit])).rows;
}

export interface CycleRow {
  feature: Feature | 'customers'; findings: number; open_approval: number; open_info: number; auto_done: number; approved: number;
  rejected: number; expired: number; undone: number; expected_value: number | null; measured: number; measured_value: number | null; last_seen: string | null;
}

/** The five steps per feature over the last p_days, plus the customer cycle that runs through suggestions and campaigns. */
export async function getCycle(db: PoolClient, days = 90): Promise<CycleRow[]> {
  const rows: CycleRow[] = (await db.query(`SELECT feature, findings, open_approval, open_info, auto_done, approved, rejected, expired, undone,
      expected_value::float8 AS expected_value, measured, measured_value::float8 AS measured_value, last_seen::text
    FROM public.insight_cycle($1)`, [days])).rows;
  const s = (await db.query(`SELECT count(*)::int AS n,
      count(*) FILTER (WHERE status = 'pending_approval' AND expires_at > now())::int AS waiting,
      count(*) FILTER (WHERE status = 'executed' AND approved_by IS NULL)::int AS auto_done,
      count(*) FILTER (WHERE status = 'executed' AND approved_by IS NOT NULL)::int AS approved,
      count(*) FILTER (WHERE status = 'rejected')::int AS rejected,
      count(*) FILTER (WHERE status = 'expired')::int AS expired,
      max(created_at)::date::text AS last_seen
    FROM public.smart_suggestions WHERE created_at >= now() - make_interval(days => $1)`, [days])).rows[0];
  const m = (await db.query(`SELECT coalesce(sum(measured), 0)::int AS measured, sum(incremental_net_profit)::float8 AS value
    FROM public.action_scoreboard($1)`, [days])).rows[0];
  rows.unshift({ feature: 'customers', findings: s.n, open_approval: s.waiting, open_info: 0, auto_done: s.auto_done, approved: s.approved,
    rejected: s.rejected, expired: s.expired, undone: 0, expected_value: null, measured: m.measured, measured_value: m.measured ? m.value : null,
    last_seen: s.last_seen });
  return rows;
}

export async function decideInsight(db: PoolClient, id: string, approve: boolean, note: string | null): Promise<void> {
  await db.query('SELECT public.decide_insight($1, $2, $3)', [id, approve, note]);
}

export async function undoInsight(db: PoolClient, id: string, note: string): Promise<void> {
  await db.query('SELECT public.undo_insight($1, $2)', [id, note]);
}

export async function setCashOnly(db: PoolClient, customerId: string, on: boolean): Promise<void> {
  await db.query('SELECT public.set_cash_only($1, $2)', [customerId, on]);
}

/** Why a candidate was held back instead of reaching the owner (0113): never an analysis on too little data. */
export const HELD_FA: Record<string, string> = {
  stale_data: 'داده تازه نیست (۱۴ روز فاکتور معتبر نیامده)',
  too_few_sales: 'فروش کافی نیست',
  no_measured_response: 'واکنش فروش به قیمت سنجیده نشده',
  not_robust: 'سود در بدترین حالت بازه ۹۵٪ ثابت نشده',
  price_finding_open: 'پیشنهاد قیمت دیگری برای همین کالا باز است',
  owner_kept_on: 'مالک آن را عمداً روشن نگه داشته',
  amount_too_small: 'مبلغ کمتر از ۱۰۰ هزار تومان',
  too_few_purchases: 'کمتر از ۲ خرید در سال (سودش معلوم نیست)',
  stale_prices: 'قیمت رقیب قدیمی است',
  recently_decided: 'اخیراً تصمیم گرفته شده یا هنوز سنجیده نشده',
};

export interface InsightRun { feature: Feature; as_of: string; checked: number; raised: number; held: Record<string, number> }

/** The latest run per feature: how many candidates were checked, raised and held, and why. */
export async function getLatestRuns(db: PoolClient): Promise<InsightRun[]> {
  return (await db.query(`SELECT DISTINCT ON (feature) feature, as_of::text, checked, raised, held
    FROM public.insight_runs ORDER BY feature, as_of DESC, ran_at DESC`)).rows;
}

export function heldText(held: Record<string, number>): string {
  return Object.entries(held).filter(([, n]) => n > 0).map(([k, n]) => `${faInt(n)}: ${HELD_FA[k] ?? k}`).join(' · ');
}
