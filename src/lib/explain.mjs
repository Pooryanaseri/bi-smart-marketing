// Numbers in plain words, so the owner needs no analyst: what changed, whether that is good, and the main reason.
// Pure functions (tested in tests/explain.test.mjs); every page uses the same wording.

const intFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 0 });
const decFmt = new Intl.NumberFormat('fa-IR', { maximumFractionDigits: 1 });
const num = (v) => (v === null || v === undefined || v === '' ? null : Number(v));

/** ۱۲٫۵ میلیون تومان / ۸۵۰ هزار تومان / ۹۰۰ تومان; a minus said in words (RTL text loses it). */
export function toman(v) {
  const n = num(v);
  if (n === null || Number.isNaN(n)) return '—';
  if (n < 0) return `منفی ${toman(-n)}`;
  if (n >= 1e9) return `${decFmt.format(Math.round(n / 1e8) / 10)} میلیارد تومان`;
  if (n >= 1e6) return `${decFmt.format(Math.round(n / 1e5) / 10)} میلیون تومان`;
  if (n >= 1e4) return `${intFmt.format(Math.round(n / 1e3))} هزار تومان`;
  return `${intFmt.format(Math.round(n))} تومان`;
}

/** Relative change; null when there is no base to compare with. */
export function change(cur, prev) {
  const c = num(cur), p = num(prev);
  if (c === null || p === null || Number.isNaN(c) || Number.isNaN(p) || p === 0) return null;
  return (c - p) / Math.abs(p);
}

/**
 * Is the change good for the store? kind 'ratio' compares in percentage points (a rate that is itself a share),
 * anything else relatively. Changes inside the tolerance are 'flat' (noise, not news).
 * @returns {{ tone: 'good'|'bad'|'flat'|'none', text: string }}
 */
export function judge(cur, prev, { lowerIsBetter = false, kind = 'amount', vs = 'دوره قبل', tolerance } = {}) {
  const c = num(cur), p = num(prev);
  if (c === null || p === null || Number.isNaN(c) || Number.isNaN(p)) return { tone: 'none', text: `بدون عدد ${vs} برای مقایسه` };
  if (kind === 'ratio') {
    const pp = (c - p) * 100;
    if (Math.abs(pp) < (tolerance ?? 1)) return { tone: 'flat', text: `تقریباً مثل ${vs}` };
    const better = lowerIsBetter ? pp < 0 : pp > 0;
    return { tone: better ? 'good' : 'bad', text: `${pp > 0 ? 'بالاتر' : 'پایین‌تر'} از ${vs} (${decFmt.format(Math.abs(pp))} واحد)؛ ${better ? 'خوب است' : 'بد است'}` };
  }
  const d = change(c, p);
  if (d === null) return { tone: 'none', text: p === 0 && c !== 0 ? `${vs} صفر بود` : `بدون عدد ${vs} برای مقایسه` };
  if (Math.abs(d) < (tolerance ?? 0.05)) return { tone: 'flat', text: `تقریباً مثل ${vs}` };
  const better = lowerIsBetter ? d < 0 : d > 0;
  return { tone: better ? 'good' : 'bad', text: `${intFmt.format(Math.round(Math.abs(d) * 100))}٪ ${d > 0 ? 'بیشتر' : 'کمتر'} از ${vs}؛ ${better ? 'خوب است' : 'بد است'}` };
}

/**
 * Sales of a period against the one before, in two or three sentences: how much, better or worse, and why
 * (fewer or more invoices, bigger or smaller baskets, more or fewer customers), with the profit left from each
 * 100 thousand toman of sales and the next step when it went down.
 * cur/prev: { revenue, net_profit, orders, aov, customers, new_customers, discount_cost }
 * @returns {{ tone: 'good'|'bad'|'flat'|'none', headline: string, reasons: string[], next: string | null, link: string | null }}
 */
export function explainSales(cur, prev, { period = 'هفته', vs = 'هفته قبل' } = {}) {
  const r = num(cur?.revenue) ?? 0, pr = num(prev?.revenue) ?? 0;
  if (r === 0 && pr === 0) {
    return { tone: 'none', headline: `در این ${period} و ${vs} فروشی ثبت نشده است.`, reasons: [],
      next: 'اگر فروش داشته‌اید، از «ثبت فروش» یا «ورود داده» واردش کنید تا تحلیل‌ها ساخته شوند.', link: '/sell' };
  }
  const d = change(r, pr);
  const tone = d === null ? 'none' : Math.abs(d) < 0.05 ? 'flat' : d > 0 ? 'good' : 'bad';
  const headline = d === null
    ? `این ${period} ${toman(r)} فروختید (${vs} فروشی نبود).`
    : tone === 'flat'
      ? `این ${period} ${toman(r)} فروختید؛ تقریباً مثل ${vs}.`
      : `این ${period} ${toman(r)} فروختید؛ ${intFmt.format(Math.round(Math.abs(d) * 100))}٪ ${d > 0 ? 'بیشتر' : 'کمتر'} از ${vs}.`;

  const reasons = [];
  const o = num(cur?.orders) ?? 0, po = num(prev?.orders) ?? 0;
  const a = num(cur?.aov), pa = num(prev?.aov);
  // which moved more: the number of invoices or the size of each (log ratios, so 2× and ½ weigh the same)
  const lo = o > 0 && po > 0 ? Math.abs(Math.log(o / po)) : 0;
  const la = a && pa ? Math.abs(Math.log(a / pa)) : 0;
  if (tone !== 'flat' && d !== null && (lo > 0 || la > 0)) {
    reasons.push(lo >= la
      ? `علت اصلی: تعداد فاکتورها از ${intFmt.format(po)} به ${intFmt.format(o)} رسید.`
      : `علت اصلی: میانگین هر فاکتور از ${toman(pa)} به ${toman(a)} رسید.`);
  }
  const c = num(cur?.customers), pc = num(prev?.customers), nc = num(cur?.new_customers);
  if (c !== null && pc !== null && c !== pc) reasons.push(`${intFmt.format(c)} مشتری خرید کردند (${vs}: ${intFmt.format(pc)})${nc ? `؛ ${intFmt.format(nc)} نفرشان بار اول بود` : ''}.`);
  const np = num(cur?.net_profit), pnp = num(prev?.net_profit);
  if (np !== null && r > 0) {
    const per = Math.round((np / r) * 100), pper = pnp !== null && pr > 0 ? Math.round((pnp / pr) * 100) : null;
    reasons.push(`سود خالص ${toman(np)}: از هر ۱۰۰ هزار تومان فروش ${intFmt.format(per)} هزار تومان سود ماند${pper !== null && pper !== per ? ` (${vs}: ${intFmt.format(pper)} هزار)` : ''}.`);
  }
  const dc = num(cur?.discount_cost);
  if (dc && r > 0 && dc / r >= 0.05) reasons.push(`تخفیف‌ها ${toman(dc)} هزینه داشت (${intFmt.format(Math.round((dc / r) * 100))}٪ فروش).`);

  let next = null, link = null;
  if (tone === 'bad') {
    if (lo >= la) { next = 'مشتریان کمتری خرید کرده‌اند: تصمیم‌های «امروز» برای برگرداندن مشتریان را ببینید.'; link = '/'; }
    else { next = 'سبد خرید کوچک‌تر شده: کالاهایی که با هم خریده می‌شوند را در «سبد و باندل» ببینید.'; link = '/basket'; }
  }
  return { tone, headline, reasons, next, link };
}

/**
 * The accounting period in words: sold, spent, left; and any line that would puzzle a non-accountant
 * (no sales recorded, a stock count surplus or shortage, a loss).
 * p: { revenue, cogs, gross, expenses, net, adjustments } (adjustments: the stock count line, + = shortage cost)
 * @returns {{ tone: 'good'|'bad'|'none', headline: string, notes: string[] }}
 */
export function explainBooks(p) {
  const rev = num(p?.revenue) ?? 0, cogs = num(p?.cogs) ?? 0, exp = num(p?.expenses) ?? 0, net = num(p?.net) ?? 0, adj = num(p?.adjustments) ?? 0;
  const notes = [];
  if (rev === 0) notes.push('در این بازه فروشی در دفاتر ثبت نشده است؛ فروش‌ها پس از ثبت فاکتور (یا انتقال خودکار شبانه) اینجا می‌آیند.');
  else notes.push(`از ${toman(rev)} فروش، ${toman(cogs)} قیمت خرید همان کالاها بود و ${toman(rev - cogs)} سود ناخالص ماند.`);
  if (adj < 0) notes.push(`شمارش انبار ${toman(-adj)} کالای بیشتر از دفاتر نشان داد؛ این مبلغ مثل درآمد حساب شده و هزینه‌ها را منفی کرده است.`);
  if (adj > 0) notes.push(`شمارش انبار ${toman(adj)} کسری نشان داد؛ این مبلغ جزو هزینه‌هاست.`);
  if (exp > 0) notes.push(`هزینه‌ها روی هم ${toman(exp)} بود.`);
  const headline = net >= 0 ? `در این بازه ${toman(net)} سود خالص ماند.` : `در این بازه ${toman(-net)} زیان شد.`;
  return { tone: rev === 0 && net === 0 ? 'none' : net >= 0 ? 'good' : 'bad', headline, notes };
}
