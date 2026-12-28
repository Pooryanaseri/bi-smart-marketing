import { obstacle } from './cycle.ts';
import type { Answers, Session } from './interview';
import type { Job, Road } from './road';
import type { Launch } from '../acquisition/launch';
export const checks = {
  recorded: 'فروش کامل ثبت شده',
  missing: 'فروش داشتیم، ثبت ناقص است',
  offline: 'صندوق هنوز همگام نشده',
  visited: 'مراجعه داشتیم، خرید نشد',
  none: 'مراجعه نداشتیم',
  closed: 'تعطیل بودیم',
};
export type State = keyof typeof checks;
export const questions = {
  repeat: 'بیشتر چه دو کالایی را با هم می‌خرند؟',
  periodic: 'مشتری معمولاً چه وقت دوباره نیاز به خرید دارد؟',
  rare: 'کدام مدرک یا نمونه تصمیم خرید را آسان می‌کند؟',
  once: 'بعد از تحویل، چه همکاری می‌تواند مشتری تازه معرفی کند؟',
  project: 'قبل از قرارداد، کدام مرحله را باید طی کرد؟',
  credit: 'شرایط مصوب پیش‌پرداخت، قسط و مدارک چیست؟',
  booking: 'کدام ساعت یا خدمت بیشترین ظرفیت خالی را دارد؟',
  unknown: 'اولین نشانه جدی بودن مشتری چیست؟',
};
export const indicators = {
  repeat: 'فروش چندقلمی',
  periodic: 'خرید تکراری',
  rare: 'پیگیری درخواست',
  once: 'اولین معرفی',
  project: 'پیگیری درخواست یا پیش‌فاکتور',
  credit: 'پیگیری متقاضی',
  booking: 'هماهنگی نوبت بعد',
  unknown: 'اولین درخواست واقعی',
};
export function firstWin(s: Session) {
  const a = s.answers;
  if (a.barrier === 'reach' || a.visits === 0)
    return { title: 'اولین درخواست یا فروش', done: s.requests > 0 || s.orders > 0 };
  if (a.barrier === 'convert' || a.barrier === 'stock') return { title: 'اولین فروش', done: s.orders > 0 };
  if (a.barrier === 'return' || a.model === 'periodic' || a.model === 'booking')
    return { title: 'ثبت موعد پیگیری', done: s.bookings > 0 };
  if (a.barrier === 'basket') return { title: 'اولین فروش چندقلمی', done: s.multi > 0 };

  if (a.model === 'once') return { title: 'فروش به مشتری معرفی‌شده', done: s.refs > 0 };

  if (a.slow) return { title: 'اولین پیگیری ثبت‌شده یا فروش', done: s.followed > 0 || s.orders > 0 };
  return { title: 'اولین فروش', done: s.orders > 0 };
}
export function paths(a: Answers, g: Launch) {
  const days = g.openDays ?? a.days,
    ticket = g.ticket ?? a.ticket;
  const need = g.baseline == null ? null : Math.max(0, g.target - g.baseline);
  const orders = ticket ? Math.ceil(g.target / ticket) : null;
  const extra = ticket && need != null ? Math.ceil(need / ticket) : null;
  const traffic = days && a.visits != null ? days * a.visits : null;
  const attainable = traffic != null && orders != null ? orders <= traffic : null;
  const basket = days && a.purchases ? Math.ceil(g.target / (days * a.purchases)) : null;
  const conversion = traffic && orders ? Math.ceil((100 * orders) / traffic) : null;
  const daily = days && extra ? Math.ceil((extra / days) * 10) / 10 : null;
  const requiredVisits =
    orders && a.purchases && a.visits && traffic != null
      ? Math.max(0, Math.ceil((orders * a.visits) / a.purchases) - traffic)
      : null;
  return { need, orders, extra, traffic, attainable, basket, conversion, daily, requiredVisits };
}
export function kit(a: Answers, job: Job) {
  const product = a.product;
  const detail = a.advantage ? ' ' + a.advantage : '';
  const call =
    a.channel === 'web'
      ? 'برای دیدن گزینه‌ها همین‌جا پیام بده.'
      : 'اگر دوست داری، گزینه‌های موجود رو با هم ببینیم.';
  const price = a.publicPrice ? ' قیمت ' + a.publicPrice.toLocaleString('fa-IR') + ' تومان.' : '';
  const pitch = 'سلام! دنبال ' + product + ' می‌گردی؟' + detail + price + ' ' + call;
  const script: Partial<Record<Job, string>> = {
    display: pitch,
    intro:
      'سلام! اگر کسی دنبال ' +
      product +
      ' بود، خوشحال می‌شیم ما رو معرفی کنی. ' +
      detail +
      ' قبل از فرستادن شماره حتماً از خودش اجازه بگیر.',
    basket: a.complement
      ? 'کنار ' + product + '، ' + a.complement + ' هم به کارت میاد؟ قیمتش رو جدا بگم؟'
      : 'کنار ' + product + '، یه گزینه مکمل هم نشون بدم؟ قیمتش رو جدا می‌گم.',
    offer: 'برای ' + product + ' دو انتخاب با قیمت و تفاوت روشن نشونت بدم؟',
    stock: 'این مدل رو فعلاً نداریم. می‌خوای یه جایگزین نزدیک به خواسته‌ات ببینی؟',
    quote: 'برای ' + product + ' چه روزی مناسبه نتیجه رو ازت بپرسم؟',
    booking: 'برای نوبت بعدی چه زمانی برات مناسبه؟ فقط با تأیید خودت ثبت می‌کنم.',
    source: 'خوشحالیم که اومدی! اگه مایلی بگو از کجا با ما آشنا شدی؟',
    terms: 'برای ' + product + '، اول پیش‌پرداخت و مبلغ هر قسط رو با شرایط مصوب مرور کنیم؟',
  };
  return script[job] ?? null;
}
export function automatic(r: Road) {
  const s = r.f.session;
  return !!(
    !r.pendingDraft &&
    r.edit &&
    r.allowed &&
    s?.answers.auto &&
    s.age < s.answers.duration &&
    !r.active &&
    !r.recent &&
    r.rank !== 0 &&
    (r.f.staff || r.f.owners) &&
    !r.decision &&
    !obstacle(s.answers, r.next) &&
    !s.conflict &&
    !s.blocked &&
    !s.answers.restriction &&
    !s.answers.stockLimit &&
    !s.priceOnly &&
    !r.f.todo &&
    !s.pending &&
    !!s.answers.responsible &&
    !['closed', 'missing', 'offline', 'unverified'].includes(s.state ?? '') &&
    !r.f.trial?.expired &&
    ['capture', 'basket', 'offer', 'source', 'stock', 'booking'].includes(r.next) &&
    r.last?.result !== 'blocked' &&
    r.last?.result !== 'replace' &&
    !(r.last?.task === r.next && (!r.evidence || r.last.age < 2))
  );
}
