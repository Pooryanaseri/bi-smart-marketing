import type { PoolClient } from 'pg';
import { faDec, faInt, faTomanCompact } from '@/lib/format';
import { TYPE_LABEL } from '@/modules/suggestions';

/**
 * The insight cycle (migrations 0112-0113): each finding of the nightly analyses, told in four plain lines —
 * data, analysis, action, value — so the owner understands it without help. Safe actions run by themselves;
 * the rest wait for the owner.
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

/** Where the full analysis lives. */
export const FEATURE_LINK: Record<Feature, string> = {
  pricing: '/pricing#rise-h', dead_stock: '/pricing', product_pnl: '/pricing#pnl-h', scoreboard: '/uplift#score-h',
  buy_plan: '/forecast#buy-h', credit: '/accounting?tab=reports#credit-h', competitors: '/competitors',
};

export const STATUS_FA: Record<Insight['status'], string> = {
  open: 'منتظر', done: 'انجام شد', rejected: 'رد شد', expired: 'دیگر لازم نیست', undone: 'برگشت داده شد',
};

const num = (v: unknown) => (v == null ? null : Number(v));
const tm = (v: unknown) => faTomanCompact(num(v));

export function valueText(v: number | null, basis: string | null): string {
  if (v == null) return '—';
  return `${faTomanCompact(v)}${basis === 'per_month' ? ' در ماه' : ''}`;
}

export interface Explained { title: string; data: string; analysis: string; action: string; value: string }

/** The four lines of a finding, in the owner's words. */
export function explain(i: Insight): Explained {
  const d = i.data, p = i.proposal, name = i.subject_name ?? '';
  const value = valueText(i.expected_value, i.value_basis);
  switch (i.action) {
    case 'set_price':
      return i.finding === 'below_cost'
        ? { title: `${name}: زیر قیمت خرید فروخته می‌شود`, data: `قیمت فروش ${tm(d.price)} · قیمت خرید امروز ${tm(d.cost)} · هفته‌ای ${faDec(num(d.weekly_units))} عدد`,
            analysis: 'هر فروش با قیمت فعلی زیان می‌دهد.', action: `قیمت از ${tm(d.price)} به ${tm(p.new_price)}`, value: `جلوگیری از زیان ${value}` }
        : { title: `${name}: جای افزایش قیمت دارد`,
            data: `هفته‌ای ${faDec(num(d.weekly_units))} عدد · قیمت خرید ${tm(d.cost)}${d.competitor_median != null ? ` · میانه رقبا ${tm(d.competitor_median)}` : ''}`,
            analysis: 'در سناریوهای بررسی‌شده، سود با قیمت پیشنهادی بیشتر برآورد شده است.',
            action: `قیمت از ${tm(d.price)} به ${tm(p.new_price)}`, value: `دست‌کم ${value}` };
    case 'markdown':
      return { title: `${name}: کالای راکد`, data: `${faInt(num(d.on_hand))} عدد در انبار که فروش نمی‌رود · قیمت خرید ${tm(d.cost)}`,
        analysis: 'در سناریوی پیشنهادی، فروش بیشتر می‌تواند هزینه تخفیف را جبران کند.',
        action: `قیمت به ${tm(p.new_price)} (${faDec(num(p.depth_pct))}٪ تخفیف)`, value };
    case 'pause_reorder':
      return { title: `${name}: زیان‌ده است`, data: `۹۰ روز اخیر: ${faInt(num(d.units))} فروش، سود ثبت‌شده ${tm(d.net_profit)}`,
        analysis: `پس از کم کردن مرجوعی (${tm(d.return_costs)})، نگهداری (${tm(d.holding_cost)}) و گرانی خرید (${tm(d.replacement_gap)})، نتیجه ${tm(d.profit_after_all)} است.`,
        action: 'دیگر در فهرست خرید نیاید', value: `جلوگیری از زیان ${value}` };
    case 'pause_action_kind':
      return { title: `پیام «${TYPE_LABEL[i.subject_key] ?? i.subject_key}» سود نداده`, data: `${faInt(num(d.measured))} کمپین با گروه مقایسه سنجیده شد`,
        analysis: 'مشتری‌هایی که این پیام را گرفتند، از آن‌هایی که نگرفتند سود کمتری دادند.', action: 'این نوع پیام خاموش شد', value: `جلوگیری از زیان ${value}` };
    case 'buy_list':
      return { title: 'فهرست خرید این هفته', data: `${faInt(num(d.products))} کالا تا رسیدن خرید بعدی کم می‌آید`,
        analysis: 'فروش پیش‌بینی‌شده از موجودی بیشتر است.', action: `فهرست آماده شد: ${tm(d.cash_needed)} خرید`,
        value: i.expected_value ? `صرفه‌جویی خرید زودتر ${value}` : 'فقط فهرست آماده شده است. تأمین کالا و کاهش کمبود هنوز تأیید نشده است.' };
    case 'cash_only':
      return { title: `${name}: نسیه به او به‌صرفه نیست`,
        data: [`طلب ${tm(d.receivable)}`, num(d.bounced_cheques) ? `${faInt(num(d.bounced_cheques))} چک برگشتی` : null, `سود یک سال ${tm(d.profit_365)}`].filter(Boolean).join(' · '),
        analysis: i.finding === 'bounced' ? 'چک برگشتی داشته است.' : `ارزشی که منتظر پولش ماندن از بین می‌برد (${tm(d.total_cost)}) از سود یک سالش بیشتر است.`,
        action: 'فروش نسیه به او فقط با ثبت خود شما', value };
    default:
      return { title: 'قیمت رقبا تغییر کرده', data: `${faInt(num(d.alerts))} هشدار تازه`, analysis: 'قیمت رقیب عوض شده یا با قیمت شما فاصله زیادی دارد.',
        action: 'بررسی کنید (قیمت شما خودکار عوض نمی‌شود)', value: '—' };
  }
}

/** What the measurement found, in one line. */
export function measuredText(i: Insight): string {
  if (i.status !== 'done' && i.measured_at == null) return '—';
  if (i.action === 'pause_action_kind' && i.measurement?.suggestions_stopped != null)
    return `${faInt(Number(i.measurement.suggestions_stopped))} پیشنهاد متوقف شد`;
  if (i.measured_value != null) {
    const amount = valueText(i.measured_value, String(i.measurement?.basis ?? ''));
    if (i.action === 'cash_only') return 'کاهش هزینه نسیه طی ۶۰ روز: '+amount;
    if (i.action === 'set_price' || i.action === 'markdown') return 'تغییر برآوردی سود ماهانه با مقایسه کالاهای دیگر: '+amount;
    return amount;
  }
  if (i.measured_at) return i.measurement?.verdict === 'too_few_sales' ? 'فروش برای سنجش کم بود' : 'قابل سنجش نیست';
  // what was not bought, or what was bought from a list, cannot be observed: no promise of a number
  if (i.action === 'buy_list' || i.action === 'pause_reorder' || i.action === 'review_competitors') return 'اثر مالی مستقیم ثبت نشده است';
  return i.status === 'done' ? `بعد از ${i.action === 'cash_only' ? '۶۰' : '۲۸'} روز سنجیده می‌شود` : '—';
}

export function insightNextStep(i: Insight): string {
  if (i.status === 'undone') return 'اقدام برگشت داده شده است. پیش از اجرای دوباره، دلیل بازگرداندن آن را بررسی کنید.';
  if (i.status !== 'done') return 'اقدامی اجرا نشده که نتیجه آن مبنای تکرار باشد.';
  if (i.action === 'buy_list' || i.action === 'pause_reorder') return 'برای بررسی تصمیم خرید، سفارش ثبت‌شده و موجودی بعدی کالا را مقایسه کنید.';
  if (i.action === 'review_competitors') return 'قیمت و موجودی رقیب را بررسی کنید و نتیجه تصمیم قیمت‌گذاری را جداگانه بسنجید.';
  if (!i.measured_at) return 'تا زمان سنجش، تصمیم به تکرار را باز بگذارید.';
  if (i.action === 'pause_action_kind') return 'تعداد توقف‌ها را در کنار کارنامه سود کمپین‌ها بررسی کنید.';
  if (i.measured_value == null) return i.measurement?.verdict === 'too_few_sales'
    ? 'برای ارزیابی، یک دوره با فروش بیشتر را بررسی کنید.' : 'پیش از تکرار، ثبت داده لازم برای سنجش را بررسی کنید.';
  if (i.action === 'cash_only') return Number(i.measured_value) > 0
    ? 'هزینه نسیه نسبت به زمان تصمیم کمتر شده است. مانده طلب و سابقه پرداخت را پیش از تغییر شرایط ببینید.'
    : 'کاهش هزینه نسیه مشاهده نشد. مانده طلب و شرایط وصول را بازبینی کنید.';
  return Number(i.measured_value) > 0
    ? 'تغییر سود نسبت به کالاهای دیگر مطلوب بوده است. فروش و هزینه خرید را دوره بعد هم بررسی کنید.'
    : 'بهبود سود مشاهده نشد. مقدار فروش و هزینه خرید را پیش از ادامه این قیمت بازبینی کنید.';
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

export async function decideInsight(db: PoolClient, id: string, approve: boolean, note: string | null): Promise<void> {
  await db.query('SELECT public.decide_insight($1, $2, $3)', [id, approve, note]);
}

export async function undoInsight(db: PoolClient, id: string, note: string): Promise<void> {
  await db.query('SELECT public.undo_insight($1, $2)', [id, note]);
}

export async function setCashOnly(db: PoolClient, customerId: string, on: boolean): Promise<void> {
  await db.query('SELECT public.set_cash_only($1, $2)', [customerId, on]);
}

/** Last night: candidates held back for too little data, and whether sales data stopped coming (0113). */
export async function getDataStatus(db: PoolClient): Promise<{ held: number; stale: boolean }> {
  const r = (await db.query(`SELECT coalesce(sum(checked - raised), 0)::int AS held, bool_or(held ? 'stale_data') AS stale
    FROM public.insight_runs WHERE as_of = (SELECT max(as_of) FROM public.insight_runs)`)).rows[0];
  return { held: r.held, stale: !!r.stale };
}
