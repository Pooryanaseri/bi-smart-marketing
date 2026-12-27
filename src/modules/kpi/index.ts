import type { PoolClient } from 'pg';

/** KPI framework (migration 0028, PDF §18). Values, definitions and evidence come from SQL; this adds Persian labels. */
export interface KpiValue {
  value: number | string | null;
  unit?: string;
  available: boolean;
  definition: string;
  evidence?: Record<string, unknown>;
  reason?: string;
}
export type KpiSection = 'customer' | 'sales' | 'profit' | 'inventory' | 'suggestions' | 'referral' | 'operational';
export interface KpiSummary {
  as_of: string;
  days: number;
  period: { from: string; to: string };
  activity_period: { from: string; to: string };
  source: string;
  customer: Record<string, KpiValue>;
  sales: Record<string, KpiValue>;
  profit: Record<string, KpiValue>;
  inventory: Record<string, KpiValue>;
  suggestions: Record<string, KpiValue>;
  referral: Record<string, KpiValue>;
  operational: Record<string, KpiValue>;
}

/** `compare`: the period before, for the comparison; today's basket model is not recomputed for it (0154). */
export async function getKpiSummary(db: PoolClient, asOf: string, days: number, compare = false): Promise<KpiSummary> {
  return (await db.query('SELECT public.kpi_summary($1::date, $2, $3) AS k', [asOf, days, compare])).rows[0].k;
}

export const SECTION_META: Record<KpiSection, { label: string; note: string }> = {
  customer: { label: 'مشتری', note: 'بر اساس فاکتورهای معتبر تا روز تحلیل' },
  sales: { label: 'فروش', note: 'فاکتورهای تکمیل‌شده دوره' },
  profit: { label: 'سود', note: 'سود خالص پس از تخفیف و اعتبار خرید' },
  inventory: { label: 'موجودی', note: 'کالاهای فعال' },
  suggestions: { label: 'پیشنهادهای هوشمند', note: 'فعالیت واقعی در بازه اخیر' },
  referral: { label: 'معرفی دوستان', note: 'دعوت و ثبت در بازه اخیر؛ سفارش‌ها در دوره فروش' },
  operational: { label: 'عملیاتی', note: 'سلامت سیستم در بازه اخیر' },
};

export const KPI_LABEL: Record<string, string> = {
  second_purchase_rate: 'نرخ خرید دوم', repeat_purchase_rate: 'سهم خریداران بازگشتی', retention_rate: 'نرخ نگهداشت',
  churn_rate: 'نرخ رفتن مشتری', vip_retention: 'نگهداشت مشتریان ویژه', avg_interpurchase_days: 'میانگین فاصله خرید', avg_clv: 'میانگین ارزش عمر مشتری',
  satisfaction: 'امتیاز رضایت', unsubscribe_rate: 'نرخ لغو اشتراک',
  revenue: 'درآمد', aov: 'میانگین ارزش سفارش', basket_size: 'اندازه سبد', cross_sell_rate: 'نرخ خرید چنددسته‌ای',
  campaign_conversion_rate: 'نرخ تبدیل کمپین', campaign_incremental_revenue: 'فروش افزایشی کمپین', upsell_rate: 'خرید کالای گران‌تر',
  bundle_take_up: 'پذیرش بسته',
  gross_margin: 'حاشیه ناخالص', net_profit: 'سود خالص', profit_per_customer: 'سود به‌ازای مشتری', campaign_roi: 'بازگشت هزینه کمپین',
  discount_cost: 'هزینه تخفیف', wallet_cost: 'هزینه اعتبار خرید', communication_cost: 'هزینه ارتباطات', cac: 'هزینه جذب هر مشتری', referral_roi: 'بازده معرفی دوستان',
  dead_stock_value: 'ارزش کالای راکد', dead_stock_change: 'تغییر ارزش کالای راکد', inventory_turnover: 'گردش موجودی',
  avg_velocity: 'میانگین سرعت فروش', stockout_rate: 'نرخ اتمام موجودی', at_risk_stock_value: 'موجودی در معرض ریسک',
  restock_accuracy: 'دقت هشدار تأمین', forecast_error: 'خطای پیش‌بینی',
  shown: 'پیشنهادهای ساخته‌شده', executed: 'پیشنهادهای اجراشده', ctr: 'نرخ کلیک', conversion: 'تبدیل پس از پیشنهاد',
  suggestion_profit: 'سود خرید پس از پیشنهاد', rule_quality: 'کیفیت قواعد سبد',
  action_success_rate: 'نرخ اجرای موفق اقدام', delivery_rate: 'نرخ تحویل پیام', job_failure_rate: 'نرخ خرابی Job',
  data_freshness_hours: 'تازگی داده', prediction_coverage: 'پوشش پیش‌بینی', segment_drift: 'رانش گروه‌ها',
  model_latency: 'تأخیر مدل', model_drift: 'رانش مدل', api_error_rate: 'نرخ خطای اتصال‌ها',
  invitations: 'دعوت‌های معرفی', registrations: 'ثبت‌نام معرفی‌شده', referred_orders: 'سفارش‌های معرفی‌شده',
  'referral.conversion': 'تبدیل معرفی (خرید اول)', reward_cost: 'هزینه پاداش رفرال', fraud_rate: 'نرخ تقلب رفرال', net_profit_per_referred_customer: 'سود به‌ازای مشتری معرفی‌شده',
};

const REASON_FA: Record<string, string> = {
  'no data in the period': 'در این دوره داده‌ای برای محاسبه نیست',
  'upsell offers are not tracked yet': 'پیشنهاد کالای گران‌تر هنوز ثبت نمی‌شود',
  'bundles are not executed yet (dead-stock bundles are owner decisions)': 'بسته هنوز اجرا نمی‌شود (تصمیم مالک است)',
  'no acquisition spend is recorded': 'هزینه جذب مشتری ثبت نمی‌شود',
  'no acquisition spend is recorded for the period': 'در این دوره هزینه‌ای برای جذب مشتری ثبت نکرده‌اید (صفحه «جذب مشتری»)',
  'no approved bundle with orders yet': 'هنوز بسته تأییدشده‌ای فروش نداشته است',
  'no new customers in the period': 'در این دوره مشتری تازه‌ای نبوده است',
  'no seller in the session': 'فروشگاهی برای این نشست مشخص نیست',
  'referrals arrive in phase 3': 'رفرال در فاز ۳ اضافه می‌شود',
  'no nightly snapshot for the start of the period': 'عکس شبانه ابتدای دوره موجود نیست',
  'needs a history of restock decisions': 'به سابقه تصمیم‌های تأمین نیاز دارد',
  'needs a history of stored forecasts': 'به سابقه پیش‌بینی‌های ذخیره‌شده نیاز دارد',
  'no stored prediction is old enough to evaluate yet': 'هنوز پیش‌بینی ذخیره‌شده‌ای به اندازه افق ۹۰ روزه قدیمی نشده است',
  'no scoring run yet': 'مدل هنوز اجرا نشده است',
  'no champion model scored yet (rule fallback has no baseline)': 'هنوز مدل قهرمان امتیاز نداده است (قاعده جایگزین مبنای رانش ندارد)',
  'not instrumented yet': 'هنوز اندازه‌گیری نمی‌شود',
  'API responses are not counted yet': 'پاسخ‌های اتصال‌ها هنوز شمرده نمی‌شوند',
};
// an English reason this list does not know yet is never shown as is: the owner gets a plain sentence instead
export const reasonFa = (r?: string) => (r ? REASON_FA[r] ?? (/[a-z]/i.test(r) ? 'هنوز داده کافی برای این عدد نیست' : r) : '');

/** KPIs where a lower value is better (no colour is implied; used only for wording). */
export const LOWER_IS_BETTER = new Set(['churn_rate', 'unsubscribe_rate', 'discount_cost', 'wallet_cost', 'communication_cost',
  'dead_stock_value', 'dead_stock_change', 'stockout_rate', 'at_risk_stock_value', 'job_failure_rate', 'data_freshness_hours', 'segment_drift',
  'forecast_error', 'model_latency', 'model_drift']);

/** Persian wording of each definition for the page; the SQL keeps the English one as the auditable source. */
export const KPI_DEF_FA: Record<string, string> = {
  second_purchase_rate: 'مشتریان با ۲ سفارش تکمیل‌شده یا بیشتر ÷ مشتریان با دست‌کم یک سفارش',
  repeat_purchase_rate: 'خریداران دوره که پیش از آن هم خریده بودند ÷ خریداران دوره',
  retention_rate: 'خریداران دوره قبل که در این دوره هم خریدند ÷ خریداران دوره قبل',
  churn_rate: 'سهم مشتریان گروه «رفته»',
  vip_retention: 'مشتریان ویژه‌ای که در این دوره خرید داشتند ÷ همه مشتریان ویژه',
  avg_interpurchase_days: 'میانگین فاصله خرید مشتریان با دو خرید یا بیشتر',
  avg_clv: 'میانگین ارزش عمر مشتری: میانگین سبد × تعداد خرید در سال × حاشیه سود × طول عمر مورد انتظار',
  satisfaction: 'میانگین امتیاز رضایت قاعده‌محور (۱ − نرخ مرجوعی، واکنش به کمپین)',
  unsubscribe_rate: 'لغو اشتراک با لینک پیام ÷ پیام‌های ارسال‌شده',
  revenue: 'جمع فاکتورهای معتبر تکمیل‌شده دوره',
  aov: 'درآمد ÷ تعداد سفارش',
  basket_size: 'تعداد اقلام ÷ سفارش تکمیل‌شده',
  cross_sell_rate: 'سفارش‌هایی با اقلام از دو دسته یا بیشتر ÷ سفارش‌ها',
  campaign_conversion_rate: 'خریداران گروه آزمون ÷ گروه آزمون کمپین‌هایی که پنجره‌شان در دوره تمام شد',
  campaign_incremental_revenue: 'Σ اندازه گروه آزمون × (میانگین درآمد آزمون − میانگین درآمد کنترل)؛ خرید ارگانیک حساب نمی‌شود',
  gross_margin: '(درآمد اقلام − بهای تمام‌شده) ÷ درآمد اقلام',
  net_profit: 'جمع سود خالص فاکتورهای معتبر تکمیل‌شده (پس از تخفیف و اعتبار خرید)',
  profit_per_customer: 'سود خالص ÷ خریداران دوره',
  campaign_roi: 'Σ سود اضافه ÷ Σ هزینه پیام و اعتبار خرید کمپین‌های سنجیده‌شده',
  discount_cost: 'جمع تخفیف فاکتورهای دوره',
  wallet_cost: 'جمع پول اعتبار خرید خرج‌شده روی فاکتورهای دوره',
  communication_cost: 'پیام‌های ارسال‌شده × هزینه هر پیام کانال',
  dead_stock_value: 'موجودی × بهای واحد کالاهای راکد',
  dead_stock_change: 'ارزش کالای راکد اکنون − ابتدای دوره (منفی یعنی کاهش)',
  inventory_turnover: 'بهای کالای فروخته‌شده دوره ÷ ارزش فعلی موجودی',
  avg_velocity: 'میانگین فروش روزانه کالاهای فعال',
  stockout_rate: 'کالاهای فعال بدون موجودی ÷ کالاهای فعال',
  at_risk_stock_value: 'ارزش موجودی کالاهای کم‌فروش یا با پوشش بیش از ۹۰ روز (هنوز راکد نشده)',
  shown: 'پیشنهادهای ساخته‌شده (بدون «بدون اقدام»)',
  executed: 'پیشنهادهای اجراشده',
  ctr: 'کلیک ÷ پیام تحویل‌شده',
  conversion: 'پیشنهادهای اجراشده که تا ۷ روز به خرید رسیدند ÷ پیشنهادهای اجراشده با نتیجه',
  suggestion_profit: 'جمع سود خریدهای پس از پیشنهاد (افزایشی نیست؛ اثر واقعی در نتیجه کمپین)',
  rule_quality: 'میانگین ضریب هم‌خرید قواعد فعال سبد خرید (چند برابر حالت تصادفی)',
  action_success_rate: 'پیشنهادهای اجراشده ÷ (اجراشده + متوقف‌شده در دروازه کمپین)',
  delivery_rate: 'پیام تحویل‌شده ÷ پیام ارسال‌شده',
  job_failure_rate: 'اجرای ناموفق Job ÷ همه اجراها',
  data_freshness_hours: 'ساعت از آخرین عکس شبانه تحلیل',
  prediction_coverage: 'مشتریان دارای زمان خرید بعدی پیش‌بینی‌شده ÷ مشتریان خریدار',
  segment_drift: 'فاصله توزیع گروه‌ها با ابتدای دوره (۰ یعنی بدون تغییر)',
  forecast_error: 'میانگین |احتمال رفتن پیش‌بینی‌شده − رفتن مشتری واقعی| آخرین پیش‌بینی‌هایی که افق ۹۰ روزه‌شان گذشته است',
  model_latency: 'مدت آخرین اجرای امتیازدهی رفتن مشتری',
  model_drift: 'PSI امتیازهای امروز در برابر دهک‌های امتیاز اعتبارسنجی مدل قهرمان (۰٫۲ یا بیشتر یعنی رانش)',
  invitations: 'دعوت‌های معرفی تأییدشده مالک', registrations: 'معرفی‌شده‌های ثبت‌شده (ردشده‌ها نه)',
  referred_orders: 'سفارش‌های معتبر مشتریان معرفی‌شده در دوره فروش', reward_cost: 'هدیه معرفی‌شده‌ها + پاداش آزادشده معرف‌ها',
  'referral.conversion': 'ثبت‌هایی که خرید اول واجد شرایطشان رسید ÷ ثبت‌ها',
  fraud_rate: 'معرفی‌هایی با امتیاز تقلب در حد بازبینی یا بیشتر', net_profit_per_referred_customer: 'سود خالص مشتریان معرفی‌شده ÷ خریداران معرفی‌شده',
  referral_roi: 'سود خالص مشتریان معرفی‌شده ÷ هزینه پاداش (افزایشی نیست)',
};

/** Share of valid invoices with a known customer (migration 0096): what the store's marketing can reach. */
export interface IdentifiedRate {
  as_of: string;
  recent: { invoices: number; identified: number; rate: number | null; unidentified_sales: number };
  by_period: { period_end: string; invoices: number; identified: number; rate: number | null }[];
  by_recorder: { kind: 'owner' | 'staff' | 'support' | 'automatic' | 'unknown' | 'former_member'; user_id: string | null; invoices: number; identified: number; rate: number | null }[];
}

export async function getIdentifiedRate(db: PoolClient, asOf: string): Promise<IdentifiedRate> {
  return (await db.query('SELECT public.identified_customer_rate($1::date) AS r', [asOf])).rows[0].r;
}

export const RECORDER_FA: Record<IdentifiedRate['by_recorder'][number]['kind'], string> = {
  owner: 'مالک', staff: 'کارمند (صندوق‌دار)', support: 'پشتیبان (مربی رشد)', automatic: 'خودکار (سایت یا ورود فایل)', unknown: 'پیش از ثبت ثبت‌کننده', former_member: 'کاربر سابق',
};

/** Sales by 30-day period in toman and in today's toman, by the store's own price index (migration 0097). */
export interface RealSalesRow { period: number; period_end: string; revenue: number; real_revenue: number; matched: number; price_change: number | null; to_today: number }

export async function getRealSales(db: PoolClient, asOf: string): Promise<RealSalesRow[]> {
  return (await db.query(`SELECT period, period_end::text, revenue::float8 AS revenue, real_revenue::float8 AS real_revenue, matched,
      price_change::float8 AS price_change, to_today::float8 AS to_today FROM public.real_sales_by_period($1::date, 14)`, [asOf])).rows;
}

export { realGrowth } from './real-growth.mjs';

/** What customers answered to the post-purchase question (migration 0100). */
export interface FeedbackSummary {
  days: number; sent: number; answered: number; response_rate: number | null; average: number | null;
  distribution: Record<string, number>;
  low: { customer_id: string; customer: string; score: number; comment: string | null; answered_at: string }[];
}

export async function getFeedbackSummary(db: PoolClient, days = 90): Promise<FeedbackSummary> {
  return (await db.query('SELECT public.feedback_summary($1) AS r', [days])).rows[0].r;
}
