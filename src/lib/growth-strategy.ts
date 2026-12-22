import type { Datum } from './growth-forecast';
import type { Pace } from './growth-target';
import type { Choice, BoardPolicy } from './growth-board';
import { plusDays } from './coaching.mjs';

export const zeroReasons = {
  open: 'فروشگاه باز بود و فروشی نداشتیم',
  holiday: 'تعطیلی برنامه‌ریزی‌شده',
  stopped: 'توقف فعالیت',
  missing: 'ثبت فروش ناقص است',
} as const;
export type Reasons = Record<string, keyof typeof zeroReasons>;
type Check = { first?: string | null; silent?: string[]; cashConflict?: boolean; notes?: Reasons };
export function markWeek(previous: Reasons = {}, today: string, start: string, reason: string) {
  const dates = Array.from({ length: 13 }, (_, i) => plusDays(today, -7 * (i + 1)));
  if (!dates.includes(start) || !(reason === 'clear' || Object.hasOwn(zeroReasons, reason)))
    throw new Error('بازه یا دلیل معتبر نیست. صفحه را تازه کن.');
  const next: Reasons = Object.fromEntries(
    Object.entries(previous).filter(([d]) => d >= dates[12] && d < today),
  );
  for (let i = 0; i < 7; i++) {
    const d = plusDays(start, i);
    if (reason === 'clear') delete next[d];
    else next[d] = reason as keyof typeof zeroReasons;
  }
  return next;
}
// Calendar goals consume calendar time, even on closures. Keep actual zeroes
// in the denominator. Missing receipts must never become zero sales.
export function capacityReport(data: Datum[], today: string, complete: boolean, check: Check = {}) {
  const days = new Map(data.map((d) => [d.date, d]));
  const duplicates = new Set<string>(),
    seen = new Set<string>();
  for (const d of data) {
    if (seen.has(d.date)) duplicates.add(d.date);
    seen.add(d.date);
  }
  const weeks: { sales: number; profit: number }[] = [];
  const zero: { start: string; reason: keyof typeof zeroReasons | 'unknown' }[] = [];
  let incomplete = 0,
    before = 0,
    active = 0;
  for (let i = 0; i < 13; i++) {
    const start = plusDays(today, -7 * (i + 1));
    if (check.first === null || (check.first && start < check.first)) {
      before++;
      continue;
    }
    let sales = 0,
      profit = 0,
      orders = 0,
      invalid = false,
      holidays = 0,
      stopped = 0,
      open = 0;
    for (let k = 0; k < 7; k++) {
      const date = plusDays(start, k),
        d = days.get(date),
        note = check.notes?.[date];
      if (
        !d ||
        duplicates.has(date) ||
        !d.valid ||
        ![d.sales, d.profit, d.orders].every(Number.isFinite) ||
        !Number.isInteger(d.orders) ||
        d.orders < 0 ||
        (!d.orders && (d.sales !== 0 || d.profit !== 0))
      ) {
        invalid = true;
        continue;
      }
      if (!d.orders) {
        if (note === 'missing' || (!note && !d.holiday && check.silent?.includes(date))) invalid = true;
        if (note === 'stopped') stopped++;
        else if (note === 'holiday' || (!note && d.holiday)) holidays++;
        else if (note === 'open') open++;
      }
      sales += d.sales;
      profit += d.profit;
      orders += d.orders;
    }
    if (!orders && days.has(start) && days.has(plusDays(start, 6)))
      zero.push({
        start,
        reason: invalid
          ? 'missing'
          : stopped === 7
            ? 'stopped'
            : holidays === 7
              ? 'holiday'
              : open === 7
                ? 'open'
                : 'unknown',
      });
    if (invalid) {
      incomplete++;
      continue;
    }
    if (orders) active++;
    weeks.push({ sales, profit });
  }
  const latest = zero.find((w) => w.start === plusDays(today, -7));
  const blocked =
    !complete || check.cashConflict || incomplete
      ? 'ثبت فروش، بهای خرید یا تطبیق صندوق ناقص است. پیش از قضاوت، داده‌ها را بررسی کن.'
      : latest?.reason === 'stopped'
        ? 'فعالیت در هفته اخیر متوقف بوده است. پیش از تعیین ظرفیت، زمان بازگشایی را بررسی کن.'
        : weeks.length < 8 || !active
          ? 'برای مقایسه حداقل هشت هفته کامل از شروع ثبت و سابقه فروش لازم است.'
          : '';
  return {
    weeks: blocked ? null : weeks,
    coverage: { before, incomplete, zero, blocked, paused: !!latest && latest.reason === 'stopped' },
  };
}
export function capacity(data: Datum[], today: string, complete: boolean) {
  return capacityReport(data, today, complete).weeks;
}
export type Capacity = ReturnType<typeof capacity>;
export function strategy(p: Pace, today: string, guard: string) {
  const weeks = p.forecast?.capacity;
  if (guard || p.date !== today || !weeks || p.uncertain || p.days < 7) return null;
  const goals = (['sales', 'profit'] as const).flatMap((key) => {
    const q = p[key];
    if (!q || !q.remaining) return [];
    const required = Math.ceil((q.remaining * 7) / p.days);
    const observed = weeks.map((w) => w[key]).sort((a, b) => b - a);
    return [{ key, required, reference: observed[2], hits: observed.filter((x) => x >= required).length }];
  });
  const joint = weeks.filter((w) => goals.every((g) => w[g.key] >= g.required)).length;
  const conflict = goals.length === 2 && joint === 0 && goals.every((g) => g.hits > 0);
  return {
    goals,
    joint,
    conflict,
    n: weeks.length,
    advice: !goals.length
      ? 'هدف محقق شده است. پیش از افزایش هزینه، ماندگاری سود و توان تأمین سفارش را بررسی کن.'
      : weeks.filter((w) => w.sales === 0).length >= 3 && !conflict
        ? 'چند هفته بدون فروش در سابقه وجود دارد. پیش از افزایش هزینه، علت وقفه‌ها و امکان تکرار فروش را بررسی کن.'
        : conflict
          ? 'فروش و سود جداگانه سابقه دارند، اما هرگز با هم به این سطح نرسیده‌اند. پیش از تخفیف، حاشیه سود و ترکیب کالا را بازبینی کن.'
          : joint === 0
            ? 'این سرعت در هفته‌های معتبر دیده نشده است. قبل از تعهد به رشد، ظرفیت تأمین و نقدینگی را با یک سفارش محدود بسنج یا افق هدف را بازبینی کن.'
            : joint < 3
              ? 'این سرعت به ندرت تکرار شده است. ابتدا یک هفته بدون افزایش هزینه ثابت آزمایش کن.'
              : 'برای این سرعت سابقه وجود دارد. در مرور هفته بعد، فروش و سود واقعی را با نیاز هدف مقایسه کن.',
  };
}
export function residual(b: { best: Choice; policy: BoardPolicy; reason: string }) {
  if (b.reason) return null;
  const { best, policy } = b;
  return {
    sales: Math.max(0, policy.gap - best.sales),
    profit: Math.max(0, policy.profitGap - best.safe),
    capital: policy.capital - best.capital,
    cash: policy.cash - best.cash,
  };
}
export const firstStep: Record<string, string> = {
  price: 'حاشیه یک قلم پرفروش را در قیمت فعلی و پیشنهادی مقایسه کن.',
  discount: 'یک تخفیف پرتکرار را انتخاب کن و سود فاکتور بدون آن را محاسبه کن.',
  training: 'از فروشنده بخواه یک گفت‌وگوی واقعی را تمرین کند و نتیجه را ثبت کن.',
  acquisition: 'هزینه جذب یک خریدار جدید را با سود خرید او بسنج.',
  dormant: 'یک قلم راکد و حداقل قیمت سودآور برای خروج آن را مشخص کن.',
  followup: 'یک استعلام بی‌پاسخ مجاز را انتخاب و نتیجه پیگیری را ثبت کن.',
  retention: 'دلیل بازنگشتن یک خریدار مجاز را بپرس و ثبت کن.',
  supply: 'برای یک قلم، قیمت تمام‌شده دو تأمین‌کننده را مقایسه کن.',
  orders: 'قبل از پذیرش پیش‌فروش، زمان تحویل یک سفارش را تأیید کن.',
  basket: 'یک جفت کالای موجود با سود مثبت را برای پیشنهاد آماده کن.',
  sms: 'مجوز مخاطبان و هزینه پیام را پیش از ارسال کنترل کن.',
  buy: 'قبل از خرید، تقاضای ثبت‌شده و نقدینگی لازم را با موجودی تطبیق بده.',
  daily: 'سهم امروز را از برنامه روزانه بردار.',
};
export function launch(choice: Choice) {
  return [...choice.rows]
    .sort((a, b) => b.safe / b.minutes - a.safe / a.minutes || b.safe - a.safe)
    .map((r) => ({ ...r, step: firstStep[r.key] ?? r.title }));
}
