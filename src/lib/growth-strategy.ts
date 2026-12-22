import type { Datum } from './growth-forecast';
import type { Pace } from './growth-target';
import type { Choice, BoardPolicy } from './growth-board';
import { plusDays } from './coaching.mjs';

// Compare complete seven-day blocks only. The third highest is a historical
// reference, not a forecast or a hard ceiling on future sales.
export function capacity(data: Datum[], today: string, complete: boolean) {
  if (!complete) return null;
  const days = new Map(data.map((d) => [d.date, d]));
  const weeks: { sales: number; profit: number }[] = [];
  for (let i = 0; i < 13; i++) {
    let sales = 0,
      profit = 0,
      orders = 0,
      valid = true;
    for (let k = 1; k <= 7; k++) {
      const d = days.get(plusDays(today, -7 * i - k));
      if (!d || !d.valid || ![d.sales, d.profit, d.orders].every(Number.isFinite)) {
        valid = false;
        break;
      }
      sales += d.sales;
      profit += d.profit;
      orders += d.orders;
    }
    if (valid && orders > 0) weeks.push({ sales, profit });
  }
  return weeks.length >= 8 ? weeks : null;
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
