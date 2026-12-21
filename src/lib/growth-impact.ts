import { plusDays } from './coaching.mjs';
import { toman } from './explain.mjs';
export const designs = {
  volume: 'افزایش تعداد اجرا',
  quality: 'بهبود کیفیت با تعداد برابر در هر جفت',
  strategy: 'تغییر سیاست قابل بازگشت در همان روز',
};
export type ProofLog = Record<string, 'yes' | 'no'>;
export type Experiment = {
  design?: keyof typeof designs;
  newCost?: number;
  setup?: number;
  log?: ProofLog;
  start: string;
  extra: string[];
  cost: number;
};
export type SalesDay = {
  date: string;
  sales: number;
  profit: number;
  orders: number;
  valid: boolean;
  events: number;
  promo: number;
  discount: number;
  identified: number;
};
export type Impact = {
  kind: 'paired' | 'history';
  message: string;
  more: string;
  status: 'pending' | 'unclear' | 'gain' | 'loss' | 'observed';
  sales?: number;
  profit?: number;
  cost?: number;
  n?: number;
  warning?: string;
  deltaCost?: number;
  roi?: number;
  probability?: number;
  protocol?: 2;
  operatingProfit?: number;
  pairsMatched?: number;
  perEvent?: number;
  range?: number[];
  verified?: number[];
};
export function schedulePairs(start: string, coin: () => boolean, cost: number): Experiment {
  const first = plusDays(start, 1);
  return {
    start: first,
    cost,
    extra: Array.from({ length: 14 }, (_, i) =>
      plusDays(first, Math.floor(i / 7) * 14 + (i % 7) + (coin() ? 7 : 0)),
    ).sort(),
  };
}
export function arm(x: Experiment, date: string) {
  if (date < x.start || date > plusDays(x.start, 27)) return 'خارج از روزهای مقایسه';
  return x.extra.includes(date) ? 'روش تازه' : 'روال معمول';
}
const fa = (n: number) => n.toLocaleString('fa-IR', { maximumFractionDigits: 2 });
const mean = (a: number[]) => a.reduce((n, x) => n + x, 0) / a.length;
const signed = (n: number) =>
  (n < 0 ? 'کاهش ' : n > 0 ? 'افزایش ' : 'بدون تغییر ') + toman(Math.abs(Math.round(n)));
// Exact two-sided randomization test of the preselected net-profit outcome.
// Keep every assigned pair, including days when the seller did not execute.
export function probability(d: number[]) {
  if (d.length !== 14 || d.some((v) => !Number.isFinite(v))) return 1;
  const threshold = Math.abs(d.reduce((a, b) => a + b, 0));
  let hit = 0;
  for (let mask = 0; mask < 16384; mask++) {
    let n = 0;
    for (let i = 0; i < 14; i++) n += mask & (1 << i) ? d[i] : -d[i];
    if (Math.abs(n) + 1e-6 >= threshold) hit++;
  }
  return hit / 16384;
}
export function evaluate(
  x: Experiment,
  days: SalesDay[],
  asOf: string,
  recorded: boolean,
  disrupted = false,
  adhered = false,
): Impact {
  const pending = (message: string): Impact => ({
    kind: 'paired',
    message,
    more: 'همه ۱۴ جفت روز باید تمام شوند. حذف انتخابی روزها مجاز نیست.',
    status: 'pending',
  });
  if (asOf < plusDays(x.start, 27)) return pending('دوره مقایسه هنوز تمام نشده است.');
  const by = new Map(days.map((v) => [v.date, v]));
  const changes: number[] = [],
    sales: number[] = [];
  let matched = 0,
    treatedProfit = 0,
    baselineProfit = 0,
    ordinary = 0,
    moreDays = 0,
    verifiedT = 0,
    verifiedC = 0,
    deviation = false,
    incremental = 0;
  const design = x.design ?? 'volume',
    newCost = x.newCost ?? x.cost,
    setup = x.setup ?? 0;
  if (![newCost, setup].every((n) => Number.isSafeInteger(n) && n >= 0))
    return pending('هزینه مقایسه نامعتبر است.');
  let runs = 0,
    normal = 0,
    executed = 0,
    promos = 0;
  for (let i = 0; i < 14; i++) {
    const a = plusDays(x.start, Math.floor(i / 7) * 14 + (i % 7)),
      b = plusDays(a, 7);
    if (x.extra.includes(a) === x.extra.includes(b)) return pending('تقویم مقایسه معتبر نیست.');
    const t = by.get(x.extra.includes(a) ? a : b),
      c = by.get(x.extra.includes(a) ? b : a);
    if (!t || !c || !t.valid || !c.valid || !recorded || !Number.isSafeInteger(x.cost) || x.cost < 0)
      return pending('کیفیت ثبت یا بهای خرید برای گزارش نهایی کافی نیست.');
    if (
      ![t.events, c.events].every((v) => Number.isSafeInteger(v) && v >= 0) ||
      ![t.profit, c.profit, t.sales, c.sales].every(Number.isFinite)
    )
      return pending('اعداد ثبت‌شده برای مقایسه معتبر نیستند.');
    if (t.events === c.events) matched++;
    treatedProfit += t.profit - t.events * newCost;
    baselineProfit += c.profit - c.events * x.cost;
    // A one-time outlay does not change sign under reassignment.
    const delta = t.events * newCost - c.events * x.cost;
    incremental += delta;
    changes.push(t.profit - c.profit - delta);
    ordinary += Number(c.events > 0);
    moreDays += Number(t.events > c.events);
    if (x.log?.[t.date] === 'yes' && t.events > 0) verifiedT++;
    if (x.log?.[c.date] === 'yes' && c.events > 0) verifiedC++;
    if (x.log?.[t.date] === 'no' || x.log?.[c.date] === 'no') deviation = true;
    sales.push(t.sales - c.sales);
    runs += t.events;
    normal += c.events;
    executed += Number(t.events > 0);
    promos += t.promo + c.promo;
  }
  incremental += setup;
  const p = probability(changes),
    operating = mean(changes),
    profit = operating - setup / 14;
  const perEvent =
    runs > 0 && normal > 0 ? Math.round(treatedProfit / runs - baselineProfit / normal) : undefined;
  const rates = (treated: boolean) => {
    const selected = days.filter(
      (d) => d.date >= x.start && d.date <= plusDays(x.start, 27) && x.extra.includes(d.date) === treated,
    );
    const total = (key: 'sales' | 'discount') => selected.reduce((sum, d) => sum + (d[key] ?? 0), 0);
    return total('discount') / Math.max(1, total('discount') + total('sales'));
  };
  const discountShift = design === 'quality' && Math.abs(rates(true) - rates(false)) >= 0.05;
  const warning = disrupted
    ? 'مالک از تغییر شرایط خبر داده است.'
    : promos
      ? 'در همین دوره پیام تبلیغاتی ثبت شده است.'
      : discountShift
        ? 'سهم تخفیف دو گروه دست‌کم پنج واحد درصد فرق دارد. کیفیت اجرا از تخفیف جدا نشده است.'
        : deviation
          ? 'اجرای متفاوت از تقویم گزارش شده است.'
          : design === 'volume' &&
              (runs - normal < Math.max(3, Math.ceil(normal * 0.1)) || moreDays < 8 || executed < 10)
            ? 'برای بررسی افزایش تعداد، حداقل ۳ اجرای بیشتر، رشد ۱۰ درصدی و افزایش در ۸ جفت لازم است. در دست‌کم ۱۰ روز تازه اجرا ثبت کن.'
            : design !== 'volume' && (ordinary < 10 || executed < 10 || verifiedT < 10 || verifiedC < 10)
              ? 'در هر گروه دست‌کم ده روز اجرای ثبت‌شده و تأیید روزانه همان روش لازم است.'
              : design === 'quality' && matched !== 14
                ? 'تعداد اجرا در همه جفت‌ها یکسان نیست. اثر کیفیت از تعداد جدا نشده است.'
                : !adhered
                  ? 'رعایت تقویم هنوز در مرور پایان دوره تأیید نشده است.'
                  : p >= 0.05
                    ? 'تفاوت سود پیش از هزینه ثابت از نوسان معمول قابل تشخیص نیست.'
                    : operating > 0 && profit <= 0
                      ? 'بهبود عملیاتی هنوز هزینه راه‌اندازی را جبران نکرده است.'
                      : Math.round(profit) === 0
                        ? 'تفاوت اقتصادی کمتر از یک تومان است.'
                        : '';
  const status = warning ? 'unclear' : profit > 0 ? 'gain' : 'loss';
  return {
    kind: 'paired',
    status,
    n: 14,
    verified: [verifiedT, verifiedC],
    protocol: 2,
    probability: p,
    operatingProfit: Math.round(operating),
    pairsMatched: matched,
    perEvent,
    range: [Math.round(Math.min(...changes) - setup / 14), Math.round(Math.max(...changes) - setup / 14)],
    deltaCost: Math.round(incremental),
    roi: !warning && incremental >= 1 ? Math.round((100 * profit * 14) / incremental) : undefined,
    profit: Math.round(profit),
    sales: Math.round(mean(sales)),
    warning,
    message:
      (warning
        ? 'نتیجه نامشخص است. ' + warning
        : status === 'gain'
          ? 'شواهد به نفع سود بیشتر در روزهای روش تازه است. تکرار محدود را بسنج.'
          : 'سود در روزهای روش تازه کمتر است. پیش از تکرار روش را بازبینی کن.') +
      ' تفاوت میانگین هر روز در ۱۴ جفت · درآمد ' +
      signed(mean(sales)) +
      '، سود پس از هزینه ثبت‌شده و ارزش زمان منظورشده ' +
      signed(profit) +
      '.',
    more:
      designs[design] +
      ' · تعداد اجرا در روزهای روش تازه ' +
      fa(runs) +
      ' و روال معمول ' +
      fa(normal) +
      '، هزینه هر اجرا در روش تازه و معمول به ترتیب ' +
      toman(newCost) +
      ' و ' +
      toman(x.cost) +
      '، هزینه راه‌اندازی ' +
      toman(setup) +
      '، تفاوت کل هزینه ' +
      signed(incremental) +
      (design === 'volume'
        ? ''
        : '، روزهای تأییدشده با اجرای ثبت‌شده ' + fa(verifiedT) + ' و ' + fa(verifiedC)) +
      (design === 'quality' ? '، تعداد جفت با حجم برابر ' + fa(matched) : '') +
      (perEvent == null ? '' : '، تغییر سود کل فروشگاه تقسیم بر تعداد اجرا (توصیفی) ' + signed(perEvent)) +
      '، تغییر روزانه پیش از هزینه ثابت ' +
      signed(operating) +
      '، احتمال دیدن اختلاف عملیاتی به این بزرگی یا بیشتر در فرض نبود اثر و پیش از هزینه ثابت ' +
      (p < 0.0001 ? 'کمتر از ۰٫۰۱' : fa(100 * p)) +
      ' درصد. نتیجه به رعایت تقویم و منتقل نشدن اثر به روز بعد وابسته است. برای فروش و سودِ هر فرد نتیجه جدا نمی‌دهد.',
  };
}
export function historical(
  days: SalesDay[],
  start: string,
  last: string,
  recorded: boolean,
  extraCost?: number,
  disrupted = false,
): Impact {
  const pending = (message: string): Impact => ({
    kind: 'history',
    status: 'pending',
    message,
    more: 'نتیجه فقط با داده کامل و چهار هفته مرجع نمایش داده می‌شود.',
  });
  if (last < start) return pending('پس از پایان روز، فروش ثبت‌شده با روزهای مشابه مقایسه می‌شود.');
  const before = days.filter((r) => r.date < start),
    after = days.filter((r) => r.date >= start && r.date <= last);
  if (
    !recorded ||
    before.length !== 28 ||
    before.filter((t) => t.orders > 0).length < 12 ||
    !after.length ||
    days.some((r) => !r.valid)
  )
    return pending('سابقه روزهای مشابه، ثبت فروش یا بهای خرید کافی نیست.');
  const key = (d: SalesDay) => new Date(d.date).getUTCDay();
  const diff = (k: 'sales' | 'profit' | 'discount' | 'orders' | 'identified' | 'promo') =>
    after.reduce((v, r) => v + r[k] - mean(before.filter((t) => key(t) === key(r)).map((t) => t[k])), 0);
  const profit = diff('profit'),
    sales = diff('sales'),
    known = extraCost != null;
  const reasons = [
    disrupted ? 'تغییر شرایط اعلام‌شده' : '',
    days.some((v) => v.promo > 0) ? 'ارسال هم‌زمان کمپین' : '',
    Math.abs(diff('discount')) >= Math.max(1, Math.abs(sales) * 0.1) ? 'تفاوت تخفیف' : '',
    after.some((r) => !r.orders) ? 'روز بدون فاکتور' : '',
    !known ? 'هزینه اضافه مشخص نیست' : '',
  ].filter(Boolean);
  return {
    kind: 'history',
    status: 'observed',
    n: after.length,
    sales: Math.round(sales),
    profit: known ? Math.round(profit - extraCost) : undefined,
    cost: extraCost,
    message:
      'در ' +
      fa(after.length) +
      ' روز، در مقایسه با میانگین همان روزهای هفته در چهار هفته پیش از شروع · درآمد ' +
      signed(sales) +
      '، سود فاکتورها ' +
      signed(profit) +
      (known ? '، تغییر سود پس از هزینه و ارزش زمان ثبت‌شده ' + signed(profit - extraCost) : '') +
      '.',
    more:
      'تغییر تعداد فاکتور ' +
      fa(diff('orders')) +
      '، تغییر تعداد فاکتور با خریدار مشخص ' +
      fa(diff('identified')) +
      '. کل روز از جمله قبل از پذیرش لحاظ شده است. قیمت، ترکیب خریداران و مناسبت‌ها می‌توانند نتیجه را تغییر دهند. این اختلاف اثر قطعی اقدام نیست.',
    warning: reasons.join('، '),
  };
}
