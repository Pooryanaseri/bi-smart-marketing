import { toLatinDigits } from './digits.mjs';
import type { AcquisitionRow, Channel } from '../modules/acquisition';

export type Inputs = {
  revenue: number;
  profit: number;
  ticket: number;
  unit: number;
  risk: number;
  budget: number;
  contact: number;
  convert: number;
  duration: number;
};
export type Spec = Inputs & {
  measureDays?: number;
  launch?: { city: string; count: number; complement: string };
  channel: Channel;
  audience: string;
  offer: string;
  alternative: string;
  anchor: string;
};
export type Arm = { people: number; buyers: number; answered: number; gain: number | null };
export type Facts = {
  people: number;
  anonymous: number;
  buyers: number;
  sales: number;
  gain: number | null;
  second: number;
  storeBuyers: number;
  storeSales: number;
  late: number;
  matched: number;
  matchedGain: number | null;
  converted: number;
  mature: number;
  matureBuyers: number;
  pipeline: number;
  waiting: number;
  costMissing: number;
  price: number;
  stock: number;
  a: Arm;
  b: Arm;
};
export function integer(value: unknown, max = 1e13) {
  const s = toLatinDigits(value ?? '').trim();
  if (!/^(?:\d+|\d{1,3}(?:[,٬]\d{3})+)$/.test(s)) return null;
  const n = Number(s.replace(/[,٬]/g, ''));
  return Number.isSafeInteger(n) && n <= max ? n : null;
}
export function targets(p: Inputs) {
  if (
    !Object.values({
      revenue: p.revenue,
      profit: p.profit,
      ticket: p.ticket,
      unit: p.unit,
      risk: p.risk,
      budget: p.budget,
      contact: p.contact,
      convert: p.convert,
      duration: p.duration,
    }).every((x) => Number.isSafeInteger(x) && x >= 0 && x <= 1e13) ||
    !(p.revenue || p.profit) ||
    !p.ticket ||
    p.unit > p.ticket ||
    p.unit <= p.risk ||
    p.duration < 1 ||
    p.duration > 90 ||
    p.contact < 1 ||
    p.contact > 100 ||
    p.convert < 1 ||
    p.convert > 100
  )
    return null;
  const margin = p.unit - p.risk;
  const buyers = Math.max(Math.ceil(p.revenue / p.ticket), Math.ceil((p.profit + p.budget) / margin));
  const leads = Math.ceil((buyers * 100) / p.convert),
    reach = Math.ceil((leads * 100) / p.contact);
  if (![buyers * p.ticket, reach, leads, buyers * margin].every(Number.isSafeInteger) || reach > 1e9)
    return null;
  return {
    buyers,
    leads,
    reach,
    margin,
    cap: Math.floor(p.budget / buyers),
    net: buyers * margin - p.budget,
  };
}
// Use realised contribution as well as projected value. Never allocate more than the remaining envelope.
export function allocation(rows: AcquisitionRow[], cash: number) {
  const total = rows.reduce((n, r) => n + r.new_customers, 0);
  const known = total ? 1 - (rows.find((r) => r.channel === 'unknown')?.new_customers ?? 0) / total : 0;
  const options = rows
    .filter(
      (r) =>
        known >= 0.6 &&
        r.channel !== 'unknown' &&
        r.new_customers >= 10 &&
        r.spend > 0 &&
        r.cac != null &&
        r.cac > 0 &&
        (r.ltv_cac ?? 0) >= 3 &&
        (r.payback ?? 0) >= 1,
    )
    .sort((a, b) => b.payback! - a.payback! || b.new_customers - a.new_customers)
    .slice(0, 3);
  const weights = options.map((r) => Math.min(4, r.payback!) * Math.sqrt(Math.min(100, r.new_customers)));
  const sum = weights.reduce((a, b) => a + b, 0);
  const split = options.map((r, i) => ({
    channel: r.channel,
    amount: Math.floor(cash * Math.min(0.6, (0.8 * weights[i]) / sum)),
    cac: r.cac!,
    payback: r.payback!,
  }));
  return { known, split, reserve: cash - split.reduce((n, r) => n + r.amount, 0) };
}
export function wilson(n: number, k: number) {
  const z = 1.96,
    q = k / n,
    r = 1 + (z * z) / n,
    m = (q + (z * z) / (2 * n)) / r,
    d = (z * Math.sqrt((q * (1 - q) + (z * z) / (4 * n)) / n)) / r;
  return { lo: m - d, hi: m + d };
}
export function compare(a: Arm, b: Arm, finished: boolean) {
  if (!finished) return 'تا پایان بازه و فرصت کامل خرید، نتیجه موقت است.';
  if (Math.min(a.people, b.people) < 30) return 'نمونه کم است. دست‌کم ۳۰ نفر در هر گروه لازم است.';
  if ([a, b].some((r) => r.answered / r.people < 0.8))
    return 'برای کمتر از ۸۰٪ افراد یکی از گروه‌ها اجرای پاسخ ثبت شده است. نتیجه نامشخص است.';
  if (a.gain == null || b.gain == null) return 'بهای خرید ناقص است. سود دو گروه قابل مقایسه نیست.';
  const x = wilson(a.people, a.buyers),
    y = wilson(b.people, b.buyers);
  const better = x.lo > y.hi ? 'الف' : y.lo > x.hi ? 'ب' : '';
  if (!better) return 'بازه‌های نرخ خرید هم‌پوشانی دارند. برتری روشن نیست.';
  if (better === 'الف' ? a.gain / a.people <= b.gain / b.people : b.gain / b.people <= a.gain / a.people)
    return 'نرخ خرید بهتر با سود بیشتر برای هر نفر همراه نبوده است. هزینه را افزایش ندهید.';
  return (
    'پاسخ ' +
    better +
    ' نرخ خرید بالاتر و سود ثبت‌شده بیشتری برای هر نفر داشته است. با هزینه مشابه در دوره بعد دوباره آزمایش کنید.'
  );
}
export type Capacity = {
  hasGoal: boolean;
  covered: boolean;
  rest: number | null;
  net: number | null;
  anchor?: string;
  waiting?: number;
  hold?: string;
};
export function coach(
  spec: Spec,
  f: Facts,
  days: number,
  reach: number | null,
  spent: number | null,
  capacity?: Capacity,
) {
  const t = targets(spec)!;
  const cash = spent == null ? null : Math.max(0, spec.budget - spent);
  const net = spent == null || f.costMissing || f.gain == null ? null : f.gain - spent - f.buyers * spec.risk;
  const sourceNet =
    spent == null || f.matchedGain == null ? null : f.matchedGain - spent - f.matched * spec.risk;
  const buyerGap = Math.max(0, t.buyers - f.buyers);
  const revenueGap = Math.max(0, spec.revenue - f.sales);
  const profitGap = net == null ? null : Math.max(0, spec.profit - net);
  const outstanding = Math.max(
    buyerGap,
    Math.ceil(revenueGap / spec.ticket),
    Math.ceil((profitGap ?? 0) / t.margin),
  );
  const achieved = outstanding === 0 && profitGap === 0 && spent != null && spent <= spec.budget;
  // The original target remains auditable. Only today's effort is recomputed.
  const changed = !!(capacity?.anchor && spec.anchor && capacity.anchor !== spec.anchor);
  const unknown = !!capacity?.hasGoal && (capacity.rest == null || capacity.net == null);
  const pause = changed
    ? 'هدف یا دوره عوض شده است. پیش از هزینه بیشتر برنامه را بازبینی کن.'
    : capacity?.covered
      ? 'با برآورد فعلی، هدف فروشگاه پوشش دارد. هزینه جذب تازه را متوقف کن و خریدهای واقعی را پیگیری کن.'
      : unknown
        ? 'سابقه خرید تکراری یا بهای کالا کافی نیست. تا بررسی ظرفیت مشتریان فعلی، هزینه جدید پیشنهاد نمی‌شود.'
        : (capacity?.hold ?? '');
  const liveNeed =
    capacity?.hasGoal && !pause
      ? Math.min(
          outstanding,
          Math.max(Math.ceil((capacity.rest ?? 0) / spec.ticket), Math.ceil((capacity.net ?? 0) / t.margin)),
        )
      : outstanding;
  const leads = pause ? 0 : Math.ceil((liveNeed * 100) / spec.convert);
  const needed = Math.max(0, leads - (f.pipeline ?? f.waiting));
  const today = days > 0 ? Math.ceil(needed / days) : 0;
  const weakConversion = f.mature >= 10 && f.matureBuyers * 100 < f.mature * spec.convert;
  const weakContact = reach != null && reach > 0 && f.people * 100 < reach * spec.contact;
  const missing = f.anonymous > 0 && f.anonymous > f.people;
  const canSpend =
    days > 0 &&
    outstanding > 0 &&
    reach != null &&
    net != null &&
    cash != null &&
    cash > 0 &&
    !f.costMissing &&
    !missing &&
    !weakConversion &&
    !weakContact;
  function next() {
    if (!days)
      return f.waiting
        ? 'جذب تمام شد. پاسخ‌های سررسیدشده را پیگیری کن.'
        : 'جذب تمام شد. خریدهای دیرهنگام تا پایان فرصت هر نفر محاسبه می‌شوند.';
    if (spent != null && spent > spec.budget)
      return 'بودجه رد شده است. هزینه تازه را متوقف و مبالغ را بررسی کنید.';
    if (f.costMissing || f.gain == null)
      return 'بهای خرید ناقص است. ابتدا هزینه کالاهای اولین خرید را تکمیل کنید.';
    if (missing) return 'استعلام‌های بدون شناسه زیادند. با رضایت خریدار، درخواست را به پرونده درست وصل کنید.';
    if (f.waiting) return 'ابتدا استعلام‌های باز را با پاسخ تعیین‌شده پیگیری کنید.';
    if (spent === null)
      return 'هزینه محل‌ها و سایر هزینه‌ها را تکمیل کنید. اگر هزینه‌ای نداشتید صفر بگذارید.';
    if (achieved) return 'هدف تعداد، درآمد و سود خرید اول در محدوده بودجه محقق شد. خرید دوم را بررسی کنید.';
    if (f.stock >= 3 && f.stock >= f.price)
      return 'کالای ناموجود را از تبلیغ کنار بگذارید یا جایگزین موجود معرفی کنید.';
    if (f.price >= 3) return 'پیش از تخفیف، قیمت نهایی و مزیت قابل اثبات را روشن کنید.';
    if (!cash)
      return 'بودجه‌ای برای تبلیغ تازه باقی نمانده است. از ویترین و معرفی مشتریان راضی استفاده کنید.';
    if (weakConversion)
      return 'نرخ خرید استعلام‌های دارای فرصت کامل خرید پایین‌تر از فرض برنامه است. دلیل نخریدن را ثبت کنید و پاسخ دو گروه را مقایسه کنید.';
    if (reach === null)
      return 'دسترسی نامشخص است. درخواست‌های واقعی و منبع آن‌ها را ثبت کنید. فعلاً بودجه را بیشتر نکنید.';
    if (weakContact)
      return 'استعلام کمتر از انتظار است. متن دعوت، تعداد مخاطبان یکتا و مسیر تماس را بررسی کنید.';
    if (!today) return 'استعلام‌های در جریان برای هدف فعلی کفایت می‌کنند. نتیجه خریدها را پیگیری کنید.';
    return 'پیشنهاد امروز را در کانال منتخب با سقف هزینه روزانه منتشر کنید و درخواست‌ها را ثبت کنید.';
  }
  const fa = (n: number) => n.toLocaleString('fa-IR');
  const gaps =
    'کسری تعداد ' +
    fa(buyerGap) +
    ' نفر · کسری درآمد ' +
    fa(revenueGap) +
    ' تومان · کسری سود ' +
    (profitGap == null ? 'نامشخص' : fa(profitGap) + ' تومان');
  const waiting = Math.max(f.waiting, capacity?.waiting ?? 0);
  const action =
    waiting && days > 0
      ? 'اول به ' + fa(waiting) + ' درخواست سررسیدشده پاسخ بده. فعلاً تبلیغ جدید شروع نکن.'
      : pause || next();
  const forecast =
    pause ||
    (achieved
      ? 'هر سه هدف در محدوده بودجه پوشش داده شد.'
      : (spent != null && spent > spec.budget ? 'بودجه رعایت نشده است. ' : '') +
        (liveNeed
          ? 'با فرض میانگین برنامه و بدون هزینه تازه، دست‌کم ' + fa(liveNeed) + ' خرید اول دیگر لازم است. '
          : '') +
        (profitGap == null ? 'تا تکمیل هزینه‌ها، تحقق هدف قابل تأیید نیست.' : ''));
  return {
    sourceNet,
    buyerGap,
    revenueGap,
    profitGap,
    achieved,
    gaps,
    forecast,
    cash,
    net,
    outstanding,
    today,
    views: Math.ceil((today * 100) / spec.contact),
    action,
    paused: !!pause || !!waiting || !days || achieved,
    liveNeed: pause ? 0 : liveNeed,
    daily:
      !pause && !waiting && canSpend && today && !f.waiting && f.price < 3 && f.stock < 3
        ? Math.floor(cash! / days)
        : 0,
  };
}
