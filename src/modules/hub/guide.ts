export const tools = {
  budget: 'پیشنهاد براساس بودجه',
  gift: 'هدیه‌یاب',
  split: 'برآورد تقسیم هزینه',
  size: 'راهنمای اندازه',
  compare: 'مقایسه دو گزینه',
};
export const topics = {
  referral_invite: 'معرفی به دوستان',
  inquiry_followup: 'پاسخ به استعلام',
  back_in_stock: 'موجود شدن دوباره',
};
export const stages = {
  needs: 'شناخت نیاز',
  compare: 'مقایسه',
  ready: 'آماده خرید',
  later: 'بعداً پیگیری شود',
  lost: 'انصراف',
};
export const scripts = {
  referral_invite: [
    'سلام! خرید از {فروشگاه} چطور بود؟ اگه دوست داشتی ما رو به یه دوست معرفی کنی، این کد رو براش بفرست: {referral_code}',
    'سلام از {فروشگاه}! کسی رو می‌شناسی که سلیقه‌ش شبیه خودت باشه؟ خوشحال می‌شیم این کد رو براش بفرستی: {referral_code}',
  ],
  inquiry_followup: [
    'سلام از {فروشگاه}! برای انتخاب {کالا} هنوز سوالی داری؟ بگو چی برات مهمه تا با هم گزینه‌ها رو سبک‌سنگین کنیم.',
    'سلام! از {فروشگاه} پیام می‌دیم. برای {کالا} چه بودجه‌ای تو ذهنته؟ اگه دوست داشتی بگو تا دقیق‌تر راهنمایی‌ت کنیم.',
  ],
  back_in_stock: [
    'سلام! یادت هست توی {فروشگاه} دنبال {کالا} بودی؟ دوباره موجود شده. اگه هنوز می‌خوایش بهمون خبر بده.',
    'سلام از {فروشگاه}! {کالا} برگشته. اگه هنوز بین چند گزینه مرددی، بگو تا توی انتخاب کمکت کنیم.',
  ],
};
export type Topic = keyof typeof topics;
export type Tool = keyof typeof tools;
export type Item = { id: string; name: string; price: number; in_stock: boolean; category: string | null };
export type Landing = {
  focus?: string | null;
  id: string;
  title: string;
  detail: string;
  category: string;
  channel: string;
  theme: 'jade' | 'wine' | 'indigo';
  tool: Tool;
};
export function money(value: string) {
  const s = value.replace(/[۰-۹٠-٩]/g, (x) => String(x.charCodeAt(0) % 16)).replace(/[,٬ ]/g, '');
  return /^\d{1,14}$/.test(s) ? Number(s) : null;
}
export function split(price: number, paid: number, months: number) {
  if (
    ![price, paid, months].every(Number.isSafeInteger) ||
    price <= 0 ||
    paid < 0 ||
    paid >= price ||
    months < 1 ||
    months > 36
  )
    return null;
  const n = price - paid;
  return { each: Math.floor(n / months), extra: n % months };
}
export function suggestions(items: Item[], budget: number | null, query: string) {
  return items
    .filter(
      (x) =>
        x.in_stock &&
        x.price > 0 &&
        (!budget || x.price <= budget) &&
        (x.name + ' ' + (x.category ?? '')).includes(query.trim()),
    )
    .sort((a, b) => (budget ? b.price - a.price : a.price - b.price));
}
export function match(
  a: { trade: string; city: string; wanted: string },
  b: { trade: string; city: string; wanted: string },
) {
  const eq = (x: string, y: string) =>
    !!x && x.trim().replace(/ي/g, 'ی').replace(/ك/g, 'ک') === y.trim().replace(/ي/g, 'ی').replace(/ك/g, 'ک');
  return (eq(a.city, b.city) ? 1 : 0) + (eq(a.wanted, b.trade) ? 2 : 0) + (eq(b.wanted, a.trade) ? 2 : 0);
}
export function response(stage: string, outcome: string, stock: boolean) {
  if (!stock) return 'قبل از قول تحویل، موجودی را بررسی کن و در صورت تمایل مشتری جایگزین پیشنهاد بده.';
  if (outcome === 'too_expensive')
    return 'چه بازه قیمتی برات مناسبه؟ می‌تونیم گزینه‌های نزدیک به بودجه‌ت رو کنار هم ببینیم.';
  if (stage === 'ready') return 'برای نهایی کردن انتخابت، درباره تحویل یا نحوه خرید سوالی داری؟';
  if (stage === 'compare')
    return 'بین کدوم دو مدل موندی؟ بگو کدوم ویژگی برات مهم‌تره تا دقیق‌تر مقایسه کنیم.';
  return 'برای چه استفاده‌ای دنبالش می‌گردی؟ اگه بگی چه چیزی برات مهم‌تره، بهتر می‌تونم کمکت کنم.';
}
export function priorities(
  remaining: number | null,
  due: number,
  pages: number,
  links: number,
  quota: number,
  waiting: number,
) {
  if (due)
    return (
      'اول ' +
      due.toLocaleString('fa-IR') +
      ' درخواست سررسیدشده را پیگیری کن. پیش از هر پیشنهاد، مانع خرید را بپرس.'
    );
  if (remaining === 0) return 'پیش از هزینه بیشتر، درآمد، سود و بودجه جذب را بررسی کن.';
  if (waiting) return 'پیشنهاد همکاری داری. سهم سود و هزینه هدیه را قبل از پذیرش مقایسه کن.';
  if (!pages) return 'یک صفحه برای نیاز پرتکرار مشتری‌ها بساز و پیوندش را فقط در یک مسیر منتشر کن.';
  if (!quota) return 'سود خرید اول را با هزینه هر دو پاداش بسنج و با یک دعوت آزمایشی شروع کن.';
  if (!links) return 'در شهر خودت یک کسب‌وکار مکمل پیدا کن و پیشنهاد همکاری بفرست.';
  return 'درخواست و خرید اول هر صفحه را مقایسه کن. پیش از افزایش هزینه، علت انصراف‌ها را بررسی کن.';
}
