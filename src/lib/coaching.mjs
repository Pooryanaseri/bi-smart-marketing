import { KITS } from './industry-kits.mjs';
import { toLatinDigits } from './digits.mjs';
import { toman } from './explain.mjs';

export const tracks = {
  records: [
    'کیفیت داده',
    'فاکتورهای دیروز را با صندوق تطبیق می‌دهم',
    'فاکتور',
    '/import',
    'کدام فروش یا برگشت هنوز ثبت نشده است؟',
  ],
  orders: [
    'بازگشت مشتری',
    'با مشتریان منتخب و مایل به ارتباط تماس می‌گیرم',
    'تماس',
    '/#calls-h',
    'کدام نیاز مشتریان قدیمی بی‌پاسخ مانده است؟',
  ],
  basket: [
    'فروش مکمل',
    'هنگام خرید، یک کالای مکمل مرتبط پیشنهاد می‌دهم',
    'پیشنهاد',
    '/basket',
    'چه محصولی واقعاً استفاده از خرید اول را آسان‌تر می‌کند؟',
  ],
  margin: [
    'حفظ سود',
    'تخفیف‌های فاکتورها را با بهای خرید مقایسه می‌کنم',
    'فاکتور',
    '/leaks',
    'کدام هزینه یا تخفیف قابل بازنگری است؟',
  ],
  stock: [
    'موجودی',
    'موجودی واقعی کالاهای پرفروش را بررسی می‌کنم',
    'کالا',
    '/products',
    'مشتری کدام کالا را خواست و پیدا نکرد؟',
  ],
  market: [
    'جذب مشتری',
    'از خریداران جدید درباره راه آشنایی با فروشگاه می‌پرسم',
    'پاسخ',
    '/acquisition',
    'کدام کانال مشتری تازه آورده است؟',
  ],
  team: [
    'تیم و بهره‌وری',
    'یک کار تکراری را با همکارم تمرین و بازبینی می‌کنم',
    'تمرین',
    '/team',
    'کدام کار را می‌توان با شرح روشن واگذار کرد؟',
  ],
  strategy: [
    'توسعه بازار',
    'با خریدار درباره یک نیاز برآورده‌نشده گفت‌وگو می‌کنم',
    'گفت‌وگو',
    '/competitors',
    'قبل از سرمایه‌گذاری چه فرضی را باید آزمود؟',
  ],
};
export const sectors = {
  ...Object.fromEntries(Object.entries(KITS).map(([id, k]) => [id, [k.label, k.tips[0]?.text ?? k.hint]])),
  general: ['سایر کسب‌وکارها', 'یک نمونه کوچک انتخاب کن و تجربه مشتری را ثبت کن.'],
  jewelry: ['طلا و جواهر', 'برای مقایسه فروش، تعداد قطعه و وزن را جدا از تغییر قیمت طلا بررسی کن.'],
  fashion: ['پوشاک', 'درخواست‌های بی‌پاسخ را به تفکیک سایز و رنگ ثبت کن.'],
  grocery: ['مواد غذایی', 'تاریخ مصرف و کسری اقلام پرتکرار را در شروع شیفت بررسی کن.'],
  service: ['خدمات', 'علت لغو نوبت را بپرس و زمان مراجعه بعدی را با مشتری هماهنگ کن.'],
};
export const barriers = {
  clarity:['ابهام در روش انجام','کار را با یک مثال توضیح بده و معیار پایان آن را در یک جمله بنویس.'],
  motivation:['اولویت یا انگیزه پایین','بگو این کار به کدام هدف خودت کمک می‌کند. اگر ارتباطی ندارد، درخواست تغییر اقدام بده.'],
  none: ['بدون مانع', 'چه چیزی کمک کرد این کار را انجام دهی؟'],
  time: ['کمبود وقت', 'کار را به یک نوبت پنج‌دقیقه‌ای بعد از باز کردن فروشگاه تقسیم کن.'],
  staff: ['کمبود نیرو', 'یک بخش کوچک را با شرح روشن به یک همکار بسپار یا دامنه کار را کم کن.'],
  money: ['کمبود بودجه', 'ابتدا یک آزمایش بدون خرید کالا و تبلیغ پولی انتخاب کن.'],
  skills: ['مهارت یا متن نامناسب', 'با این پرسش تمرین کن «چه چیزی انتخاب را برای شما آسان‌تر می‌کند؟»'],
  worry: ['نگرانی از واکنش مشتری', 'ابتدا برای گفت‌وگو اجازه بگیر و اگر تمایلی نبود ادامه نده.'],
  fit: ['راهکار نامناسب', 'فرض اولیه را بازبینی کن و یک روش متفاوت بیازما.'],
  stock: ['نبود کالا', 'مورد ناموجود و جایگزین مورد قبول مشتری را ثبت کن.'],
  other: ['مانع دیگر', 'کوچک‌ترین بخش تحت کنترل خودت را مشخص کن.'],
};
export const periods = {
  day: ['امروز', 1],
  week: ['هفتگی', 7],
  month: ['۳۰ روزه', 30],
  quarter: ['۹۰ روزه', 90],
};
export const decisions = { repeat: 'ادامه روش', adapt: 'تغییر روش', stop: 'توقف روش' };
export const levels = [
  'بررسی نکرده‌ام',
  'موردی انجام می‌دهم',
  'منظم ثبت می‌کنم',
  'نتیجه را می‌سنجم و اصلاح می‌کنم',
];
const fa = (n) => Number(n).toLocaleString('fa-IR', { maximumFractionDigits: 1 });
export function plusDays(day, n) {
  const d = new Date(day + 'T00:00:00Z');
  d.setUTCDate(d.getUTCDate() + n);
  return d.toISOString().slice(0, 10);
}
// Descriptive comparison. The sales diagnosis is independent of attribution to an intervention.
export function diagnose({ week: w, usual: u }, stock = 0) {
  if (!w.orders || !u.orders || u.revenue <= 0 || w.revenue <= 0)
    return {
      key: 'records',
      why: 'برای مقایسه سبد و تعداد فاکتورها داده کافی نداریم. ابتدا ثبت فروش، برگشت و روزهای تعطیل را بررسی کن.',
    };
  const basket = w.revenue / w.orders,
    prior = u.revenue / u.orders;
  const count = w.orders / u.orders,
    size = basket / prior;
  const summary =
    'تعداد فاکتور از میانگین ' +
    fa(u.orders) +
    ' به ' +
    fa(w.orders) +
    ' و متوسط مبلغ فاکتور از ' +
    toman(prior) +
    ' به ' +
    toman(basket) +
    ' رسیده است.';
  if (stock > 0 && count < 1)
    return {
      key: 'stock',
      why: summary + ' هم‌زمان برای ' + fa(stock) + ' کالا کسری گزارش شده است. آیا تقاضای بی‌پاسخ داشته‌ای؟',
    };
  if (Math.min(count, size) < 1) return { key: count <= size ? 'orders' : 'basket', why: summary };
  if (w.net_profit / w.revenue < u.net_profit / u.revenue)
    return {
      key: 'margin',
      why: summary + ' نسبت سود ثبت‌شده به مبلغ فروش کمتر شده است. کامل بودن بهای خرید را بررسی کن.',
    };
  return { key: 'market', why: summary + ' کدام راه جذب خریدار ارزش تکرار دارد؟' };
}
export function coachingPlan(diagnosis, profile, history) {
  const last = history[0];
  const recent = history
    .filter((h) => !h.review?.disrupted)
    .slice(0, 5)
    .map((x) => x.checks.find((c) => c.barrier !== 'none')?.barrier)
    .filter(Boolean);
  const repeated = recent.find((k) => recent.filter((b) => b === k).length >= 2);
  const key =
    diagnosis.key === 'records' ? 'records' : last?.review.decision === 'repeat' ? last.focus : diagnosis.key;
  const adapted = last?.review.decision === 'adapt' && last.focus === key;
  const choice =
    last?.review.decision === 'stop' && last.focus === key && key !== 'records'
      ? key === 'basket'
        ? 'orders'
        : 'basket'
      : key;
  const light =
    last?.review.outcome === 'miss' ||
    profile.minutes <= 10 ||
    repeated === 'time' ||
    last?.done < last?.target;
  const limit = light || last?.confidence < 7 ? 1 : profile.minutes >= 30 ? 5 : 3;
  return {
    choice,
    limit,
    repeated,
    adapted,
    tip: repeated ? barriers[repeated][1] : (sectors[profile.sector ?? 'general'] ?? sectors.general)[1],
  };
}
export function reflection(a, today) {
  const age = Math.floor((Date.parse(today) - Date.parse(a.started)) / 86400000);
  const recent = a.checks[0];
  const repeated =
    recent?.barrier &&
    recent.barrier !== 'none' &&
    a.checks.some((c) => c.day !== recent.day && c.barrier === recent.barrier);
  if (a.done >= a.target)
    return 'از نتیجه چه شواهدی داری؟ اگر کار کامل شد ولی نتیجه تغییر نکرد، کدام فرض را بازبینی می‌کنی؟';
  if (repeated)
    return (
      'مانع «' +
      barriers[recent.barrier][0] +
      '» در چند روز تکرار شد. چه چیزی را می‌توانی حذف کنی یا به دیگری بسپاری؟'
    );
  if (today >= a.due) return 'کدام بخش برنامه واقع‌بینانه نبود؟ برای آزمایش بعد چه تغییری می‌دهی؟';
  if (age >= 30 && a.period === 'quarter')
    return 'در یک ماه گذشته چه چیزی درباره نیاز مشتری آموختی؟ با این شواهد کدام فرض رشد را تغییر می‌دهی؟';
  if (age >= 6) return 'این هفته چه چیزی بهتر از انتظار پیش رفت؟ یک تغییر برای هفته بعد انتخاب کن.';
  if (a.confidence < 7) return 'با چه تغییر کوچکی انجام کار برایت آسان‌تر می‌شود؟';
  return 'امروز چه چیزی را می‌توانی امتحان کنی؟ نتیجه را حتی اگر کوچک بود ثبت کن.';
}
export function nextStep(a, today) {
  if (!a) return 'از بین راه‌های رشد، یک اقدام کوچک و قابل سنجش انتخاب کن.';
  const meeting = a.checks.find((c) => c.session)?.session;
  if (meeting?.due && meeting.due <= today && today <= a.due)
    return 'قرار تو «' + meeting.next + '» بود. چه مقدار از آن را انجام دادی؟';
  if (a.done >= a.target) return 'تعهدت انجام شد. نتیجه چه تفاوتی با انتظارت داشت؟';
  if (a.due < today) return 'موعد گذشته است. مانع را ثبت کن و درباره تغییر روش تصمیم بگیر.';
  const days = 1 + Math.round((Date.parse(a.due) - Date.parse(today)) / 86400000);
  const count = Math.ceil((a.target - a.done) / days);
  const last = a.checks[0];
  const elapsed = Math.floor((Date.parse(today) - Date.parse(a.started)) / 86400000);
  const weekly = elapsed >= 7 && (!last || Date.parse(today) - Date.parse(last.day) >= 7 * 86400000);
  const intro = weekly
    ? 'مرور هفتگی عقب افتاده است. چه چیزی باید تغییر کند؟ '
    : last?.day === today
      ? last.session
        ? 'قرار بعدی ثبت شد. '
        : 'پیشرفت امروز ثبت شد. برنامه باقیمانده را بررسی کن. '
      : '';
  if (last?.day === today)
    return intro + (last.barrier !== 'none' ? barriers[last.barrier][1] : reflection(a, today));
  return (
    intro +
    (a.due === today ? 'امروز موعد مرور است. ' : '') +
    'پیشنهاد امروز، ' +
    fa(count) +
    ' ' +
    a.unit +
    ' · ' +
    a.action +
    (last && last.barrier !== 'none' ? ' — ' + barriers[last.barrier][1] : '')
  );
}
export function readFields(form) {
  const text = (k, max = 180, min = 0) => {
    const s = String(form.get(k) ?? '').trim();
    if (s.length < min || s.length > max) throw new Error('طول متن را بررسی کن.');
    return s;
  };
  const integer = (k, min, max) => {
    const s = toLatinDigits(text(k)).replace(/[٬,]/g, '');
    if (!/^\d+$/.test(s) || Number(s) < min || Number(s) > max)
      throw new Error('عدد واردشده در محدوده مجاز نیست.');
    return Number(s);
  };
  const key = (k, options) => {
    const v = text(k);
    if (!Object.hasOwn(options, v)) throw new Error('یکی از گزینه‌های معتبر را انتخاب کن.');
    return v;
  };
  return { text, integer, key };
}
