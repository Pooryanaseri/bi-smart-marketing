import type { Answers } from './interview';
import type { Job, Entry, Facts } from './road';
export const priorities = {
  unknown: 'هنوز روشن نیست',
  reach: 'مشتری کافی ندارم',
  convert: 'می‌آیند و خرید نمی‌کنند',
  basket: 'مبلغ خرید پایین است',
  return: 'مشتری برنمی‌گردد',
  stock: 'کالا کم می‌آورم',
  full: 'ظرفیت تکمیل است',
  cash: 'نقدینگی یا سود کافی ندارم',
  team: 'اجرای تیم مشکل دارد',
};
export const probes = {
  unknown: 'آخرین باری که فروش طبق انتظار پیش نرفت چه شد؟',
  reach: 'مشتری قبلاً از کجا می‌آمد؟ چه تغییری رخ داده؟',
  convert: 'در چند مراجعه ناموفق، انصراف بیشتر در کدام مرحله تکرار شد؟',
  basket: 'چه چیزی مانع اضافه شدن یک کالای مرتبط شد؟',
  return: 'مشتری بعد از چه مدتی دوباره نیاز پیدا می‌کند؟',
  stock: 'کدام درخواست را نتوانستید به موقع تحویل دهید؟',
  full: 'محدودیت اصلی کجاست و چه کاری را می‌شود کم کرد؟',
  cash: 'در آخرین فروش، چه مبلغی در کالا، هزینه یا مطالبات ماند؟',
  team: 'کار در کدام مرحله و به چه دلیل متوقف شد؟',
};
export const causes = {
  unknown: 'هنوز نمی‌دانیم',
  price: 'قیمت یا شرایط پرداخت',
  stock: 'موجودی یا تحویل',
  trust: 'ابهام یا اعتماد',
  traffic: 'دیده نشدن',
  follow: 'نبود پیگیری',
  mix: 'نبود پیشنهاد مکمل مناسب',
  capacity: 'توان اجرا یا تأمین',
  cash: 'هزینه یا وصول پول',
};
export const why = {
  unknown: 'از کجا می‌توانیم علت را بررسی کنیم؟',
  price: 'قیمت کل، پیش‌پرداخت یا مبلغ قسط؟ مشتری چه گفت؟',
  stock: 'چرا گزینه جایگزین یا زمان تحویل مناسب نبود؟',
  trust: 'چه مدرک یا توضیحی کم بود؟',
  traffic: 'مخاطب پیشنهاد را دید؟ راه سفارش روشن بود؟',
  follow: 'موعد، اجازه تماس یا مسئول پیگیری مشخص نبود؟',
  mix: 'مکمل موجود نبود یا به مشتری پیشنهاد نشد؟',
  capacity: 'زمان، نفر یا موجودی کدام محدود است؟',
  cash: 'هزینه، زمان وصول یا سرمایه در موجودی؟',
};
export const proofs = { guess: 'حدس اولیه', seen: 'مشاهده مستقیم یا گفته مشتری', record: 'سند یا ثبت صندوق' };
export const readiness = {
  unknown: 'هنوز بررسی نشده',
  ready: 'وقت، دسترسی و امکانات کافی داریم',
  blocked: 'مانع اجرا داریم',
};
export const methods = {
  none: 'مشخص نیست',
  review: 'بررسی شواهد با مربی',
  capture: 'ثبت فروش',
  display: 'نمایش محصول',
  basket: 'فروش مکمل',
  offer: 'پیشنهاد جایگزین',
  stock: 'جایگزین موجود',
  terms: 'شرایط اقساط',
  quote: 'پیگیری درخواست',
  booking: 'موعد بعدی',
  intro: 'معرفی همکار',
  source: 'ثبت راه آشنایی',
  listen: 'ثبت علت نخریدن',
  fit: 'مدل یا سایز',
  budget: 'گزینه اقتصادی',
};
export const decisions = {
  wait: 'انتظار تا مرور اجرا',
  data: 'تکمیل ثبت‌ها',
  commercial: 'انتظار تا نتیجه تجاری',
  due: 'موعد پیگیری مشتری',
  adjust: 'اصلاح',
  stop: 'توقف',
  continue: 'ادامه محدود',
  expand: 'بررسی توسعه',
};
export type Decision = keyof typeof decisions;
export function failedBefore(a: Answers, k: Job) {
  if (a.historyBad === k) return true;
  const tags: Partial<Record<Job, RegExp>> = {
    basket: /مکمل|چندقلم/,
    display: /نمایش|ویترین/,
    intro: /معرفی/,
    booking: /نوبت|رزرو/,
    quote: /پیگیری/,
    offer: /جایگزین/,
    terms: /اقساط/,
  };
  return !!(a.failed && tags[k]?.test(a.failed));
}
export function readyToAct(a: Answers) {
  return !!(
    a.confirmed &&
    a.responsible &&
    a.source &&
    a.outcome &&
    a.concern &&
    a.readiness === 'ready' &&
    a.action &&
    a.action !== 'none'
  );
}
export function obstacle(a: Answers, k: Job) {
  if (a.readiness === 'blocked' || a.restriction || a.stockLimit)
    return 'محدودیت اجرا را با مالک رفع و توافق را تازه کنید.';
  if (failedBefore(a, k) && !a.changed)
    return 'این روش قبلاً جواب نداده است. قبل از تکرار، تغییر مشخصی ثبت کنید.';
  if (a.version93 && (!readyToAct(a) || a.action !== k))
    return 'روش، نتیجه مورد انتظار، مسئول، آمادگی، ثبت و توافق مالک را تکمیل کنید.';
  return '';
}
export function evaluate(f: Facts, last: Entry | undefined, evidence: number): Decision | null {
  const s = f.session;
  if (!s || !last || !last.result || !last.meetingId || last.meetingId !== s.id) return null;
  if (last.result !== 'done' || s.blocked || s.answers.readiness === 'blocked') return 'stop';
  if (f.visit?.late) return 'due';
  if (f.visit?.state === 'lost') return 'stop';
  if (f.visit?.state === 'sold' && !f.visit.matched) return 'data';
  if (last.age < (last.reviewDays ?? 7)) return 'wait';
  if (f.visit?.active) return 'commercial';
  const verified = f.visit?.state === 'sold' && f.visit.matched;
  if (verified && (f.successDays ?? 0) < 3) return 'continue';
  if (f.visit?.state === 'closed') return 'adjust';
  if (['missing', 'offline', 'unverified'].includes(s.state ?? '') && !last.confirmed && !verified)
    return 'data';
  if (s.conflict || s.priceOnly) return 'adjust';
  if (!evidence && !verified) return 'adjust';
  if (s.answers.slow && s.answers.cycle && last.age < s.answers.cycle && !f.afterMatch && !verified)
    return 'commercial';
  const repeated =
    (last.task === 'basket' && evidence >= 3 && (f.afterBasketDays ?? 0) >= 2) ||
    (['intro', 'source', 'display', 'quote', 'booking', 'offer', 'terms', 'stock', 'fit', 'budget'].includes(
      last.task,
    ) &&
      ((f.successDays ?? 0) >= 3 ||
        (evidence >= 3 &&
          (last.task === 'intro'
            ? (f.refDays ?? 0)
            : last.task === 'source'
              ? (f.sourceDays ?? 0)
              : last.task === 'display'
                ? (f.contactDays ?? 0)
                : last.task === 'quote'
                  ? (f.followDays ?? 0)
                  : last.task === 'booking'
                    ? (f.bookingDays ?? 0)
                    : 0) >= 2)));
  if (
    repeated &&
    s.answers.readiness === 'ready' &&
    !s.answers.restriction &&
    !s.answers.stockLimit &&
    s.answers.barrier !== 'full' &&
    (!f.trial || (!f.trial.expired && f.trial.gap > 0 && (f.trial.profit ?? 0) >= 0))
  )
    return 'expand';
  return 'continue';
}
export const advice = {
  data: 'ثبت فروش یا همگام‌سازی را کامل کنید. تا آن زمان درباره اثر اقدام قضاوت نمی‌کنیم.',
  commercial: 'زمان بررسی اجرا رسیده است. برای نتیجه خرید تا موعد مشتری صبر کنید.',
  due: 'موعد مشتری رسیده است. نتیجه را در موعدهای صندوق ثبت کنید.',
  wait: 'تا زمان مرور، ثبت‌ها را کامل کنید. کار تازه لازم نیست.',
  stop: 'اجرای قبلی متوقف شد. مانع را با مسئول رفع کنید.',
  adjust: 'شاهد کافی یا سازگار نداریم. اجرا و ثبت را بررسی و یک عامل را تغییر دهید.',
  continue: 'نشانه ثبت شد. با مالک بررسی کنید کدام بخش مؤثر بود و آیا در مقیاس محدود تکرار شود.',
  expand: 'نشانه‌های مثبت در روزهای مختلف ثبت شد. قبل از گسترش، سود، ظرفیت و رضایت مالک را بررسی کنید.',
};

export function specialty(a: Answers) {
  if (a.priority === 'cash' || a.cause === 'cash' || a.economy === 'cash')
    return ['/accounting', 'بررسی وصول و هزینه‌ها', 'شکاف هزینه و وصول مشخص شد'];
  if (a.priority === 'team' || a.cause === 'capacity' || a.economy === 'full' || a.priority === 'full')
    return ['/team', 'بررسی عملکرد تیم', 'مانع اجرای سفارش رفع شد'];
  if (a.cause === 'price') return ['/pricing', 'بررسی قیمت و حاشیه سود', 'مانع قیمت مشخص شد'];
  if (a.cause === 'stock' || a.barrier === 'stock' || a.economy === 'stock')
    return ['/replenishment', 'بررسی موجودی و تأمین', 'راه تأمین مشخص شد'];
  if (a.barrier === 'reach' || a.cause === 'traffic')
    return ['/acquisition/hub', 'جذب و پیگیری مشتری', 'مسیر جذب مشخص شد'];
  if (a.barrier === 'return' || a.model === 'periodic' || a.model === 'booking' || a.cause === 'follow')
    return ['/customers', 'بررسی مشتریان و بازگشت', 'زمان نیاز بعدی مشخص شد'];
  if (a.barrier === 'basket' || a.cause === 'mix')
    return ['/basket', 'بررسی سبد و مکمل‌ها', 'مکمل مناسب مشخص شد'];
  if (a.barrier === 'convert' || a.slow) return ['/inquiries', 'بررسی درخواست‌ها', 'مرحله توقف مشخص شد'];
  return ['/report', 'بررسی فروش و سود', 'علت مانع با شاهد بررسی شد'];
}
export function observation(k: Job, a?: Answers) {
  if (k === 'review' && a) return specialty(a)[2];
  const labels: Partial<Record<Job, string>> = {
    stock: 'مشتری جایگزین را پذیرفت یا فرصت حفظ شد',
    terms: 'متقاضی وارد مرحله بعد شد',
    fit: 'مدل یا سایز مناسب پذیرفته شد',
    budget: 'گزینه متناسب با بودجه پذیرفته شد',
    offer: 'مشتری گزینه جایگزین را پذیرفت',
    handoff: 'مانع اجرا رفع شد',
    setup: 'مسئول و روش ثبت مشخص شد',
  };
  return labels[k];
}
