/**
 * Shared analytical metric contracts.
 *
 * This registry documents ownership and source-of-truth boundaries; it deliberately
 * does not reimplement SQL calculations. A metric is promoted to "reconciled" only
 * after its SQL definition, accounting treatment, time window and reversal rules
 * have been compared with every consumer.
 */
export type MetricStatus = 'source-identified' | 'reconciliation-required';

export interface MetricContract {
  /** Stable identifier used in code, reports and documentation. */
  id: string;
  /** Human-readable Persian label. */
  label: string;
  /** Domain that owns the definition; consumers must not redefine it. */
  owner: string;
  /** Existing canonical query/function or view. */
  source: string;
  /** Scope is intentionally explicit to prevent similarly named figures being conflated. */
  scope: string;
  /** Known consumers; this list is an inventory aid, not an exhaustive runtime dependency graph. */
  consumers: readonly string[];
  status: MetricStatus;
  /** Why this contract is not yet considered fully reconciled, when applicable. */
  reconciliationNote?: string;
}

export const METRIC_CONTRACTS = [
  {
    id: 'goals.merchandise_revenue',
    label: 'درآمد فروش کالا برای هدف دوره',
    owner: 'goals',
    source: 'readGoalPlan / public.v_valid_invoices',
    scope: 'مجموع subtotal منهای discount_amount در فاکتورهای تکمیل‌شده و معتبر، از شروع دوره تا روز مبنا به وقت کسب‌وکار.',
    consumers: ['امروز', 'صفحه هدف', 'کیمیاگر'],
    status: 'source-identified',
  },
  {
    id: 'sales.revenue',
    label: 'فروش معتبر',
    owner: 'profitability',
    source: 'public.sales_summary',
    scope: 'فروش فاکتورهای معتبر در بازه گزارش؛ جزئیات تخفیف، مرجوعی و ابطال تابع تعریف SQL است.',
    consumers: ['داشبورد امروز', 'گزارش فروش', 'هدف سود', 'تحلیل مشتری', 'REST API فروش و سود'],
    status: 'source-identified',
  },
  {
    id: 'sales.net_profit.operational',
    label: 'سود عملیاتی تحلیلی',
    owner: 'profitability',
    source: 'public.sales_summary',
    scope: 'سود گزارش‌شده در تحلیل فروش؛ نباید بدون تطبیق با دفاتر حسابداری «سود حسابداری» نامیده شود.',
    consumers: ['داشبورد امروز', 'گزارش فروش', 'هدف سود', 'پیشنهادها', 'REST API فروش و سود'],
    status: 'reconciliation-required',
    reconciliationNote: 'باید با بهای تمام‌شده، هزینه‌های ثبت‌شده و سیاست شناسایی درآمد در حسابداری تطبیق داده شود.',
  },
  {
    id: 'accounting.net_profit',
    label: 'سود خالص حسابداری',
    owner: 'accounting',
    source: 'public.acc_profit_loss',
    scope: 'سود و زیان دفاتر در بازه انتخابی؛ مرجع گزارش حسابداری است.',
    consumers: ['حسابداری', 'گزارش‌های مالی'],
    status: 'source-identified',
  },
  {
    id: 'customer.rfm',
    label: 'تازگی، دفعات و مبلغ خرید مشتری',
    owner: 'customer-intelligence',
    source: 'public.customer_rfm',
    scope: 'محاسبه مشتری در تاریخ مبنا؛ مرزبندی گروه‌ها تابع تنظیمات تحلیل فروشگاه است.',
    consumers: ['گروه‌بندی مشتریان', 'تحلیل وفاداری', 'تحلیل مشتریان در حال رفتن', 'بازاریابی', 'REST API تحلیل تازگی، دفعات و مبلغ خرید'],
    status: 'source-identified',
  },
  {
    id: 'inventory.velocity',
    label: 'سرعت فروش کالا',
    owner: 'inventory',
    source: 'public.inventory_intelligence',
    scope: 'واحد فروش‌رفته در پنجره زمانی تعریف‌شده در تابع؛ فاکتورهای نامعتبر نباید وارد شوند.',
    consumers: ['موجودی', 'پیش‌بینی تقاضا', 'برنامه خرید', 'کالای راکد', 'REST API موجودی، راکد، هشدار تأمین و سرعت فروش'],
    status: 'source-identified',
  },
  {
    id: 'basket.affinity',
    label: 'هم‌خریدی کالاها',
    owner: 'basket-analysis',
    source: 'public.market_basket_active_rules / public.market_basket_rules',
    scope: 'رابطه خرید هم‌زمان کالاها؛ مرزها و تعریف سبد باید در SQL مرجع بماند.',
    consumers: ['پیشنهاد بسته', 'تحلیل سبد خرید', 'پیشنهاد فروش مکمل', 'REST API تحلیل سبد خرید'],
    status: 'source-identified',
  },
  {
    id: 'market.benchmark',
    label: 'مقایسه عملکرد با هم‌صنف‌ها',
    owner: 'profitability',
    source: 'public.my_benchmark',
    scope: 'میانگین‌های تجمیعی هم‌صنف؛ گروه‌های کمتر از ۵ فروشگاه نمایش داده نمی‌شوند و محاسبه در SQL مرجع است.',
    consumers: ['تحلیل عملکرد', 'REST API مقایسه عملکرد فروشگاه'],
    status: 'source-identified',
  },
] as const satisfies readonly MetricContract[];

/** Look up a contract without allowing callers to mutate the shared registry. */
export function getMetricContract(id: string): MetricContract | undefined {
  return METRIC_CONTRACTS.find((metric) => metric.id === id);
}

/** Return contracts owned by one domain. */
export function getMetricsByOwner(owner: string): readonly MetricContract[] {
  return METRIC_CONTRACTS.filter((metric) => metric.owner === owner);
}
