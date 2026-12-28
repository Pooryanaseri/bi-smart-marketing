import type { PoolClient } from 'pg';
import { toLatinDigits } from '../../lib/digits.mjs';
import { barriers, saveLaunch } from '../acquisition/launch.ts';
import type { Job } from './road';
export const models = {
  repeat: 'خرید پرتکرار',
  periodic: 'مراجعه دوره‌ای',
  rare: 'خرید کم‌تکرار',
  once: 'یک‌بار خرید',
  project: 'پروژه یا قرارداد',
  credit: 'اقساطی',
  booking: 'خدمت نوبتی',
  unknown: 'هنوز مشخص نیست',
};
export const channels = {
  shop: 'حضوری',
  web: 'آنلاین',
  referral: 'معرفی همکار یا مشتری',
  mixed: 'ترکیبی',
  unknown: 'نامشخص',
};
export const budgets = { none: 'فقط بدون هزینه', approval: 'هزینه فقط پس از تأیید مالک' };
function pick<T extends Record<string, string>>(form: FormData, key: string, list: T) {
  const v = String(form.get(key));
  if (!Object.hasOwn(list, v)) throw Error('گزینه‌های جلسه را بررسی کن.');
  return v as keyof T & string;
}
export function interview(form: FormData) {
  const model = pick(form, 'model', models),
    channel = pick(form, 'channel', channels),
    budget = pick(form, 'budget', budgets),
    reported = pick(form, 'barrier', barriers);
  function count(key: string, max = 100000) {
    const raw = toLatinDigits(String(form.get(key) ?? ''))
      .trim()
      .replace(/[,٬]/g, '');
    if (!raw) return null;
    if (!/^\d+$/.test(raw) || Number(raw) > max) throw Error('اطلاعات عددی جلسه را بررسی کن.');
    return Number(raw);
  }
  const visits = count('visits'),
    purchases = count('purchases'),
    buyers = count('buyers'),
    days = count('days', 30),
    ticket = count('ticket', 1e13),
    cycle = count('cycle', 365);
  if (
    (visits != null && purchases != null && purchases > visits) ||
    (buyers != null && purchases != null && purchases > buyers) ||
    days === 0 ||
    buyers === 0 ||
    ticket === 0 ||
    cycle === 0
  )
    throw Error('تعداد خریداران، مراجعه، ظرفیت و روزها با هم سازگار نیستند.');
  const product = String(form.get('product') ?? '').trim();
  if (product.length > 60 || !product) throw Error('نام یک محصول یا خدمت را بنویس.');
  const slow = ['rare', 'once', 'project', 'credit'].includes(model) || (cycle ?? 0) > 14;
  const barrier: keyof typeof barriers =
    reported === 'full' || (buyers != null && purchases === buyers)
      ? 'full'
      : visits === 0
        ? 'reach'
        : reported !== 'unknown'
          ? reported
          : !slow && visits != null && visits >= 10 && purchases != null && purchases * 5 < visits
            ? 'convert'
            : purchases != null && buyers != null && purchases < buyers && visits === purchases
              ? 'reach'
              : 'unknown';
  return {
    product,
    model,
    channel,
    budget,
    reported,
    barrier,
    visits,
    purchases,
    buyers,
    days,
    ticket,
    slow,
    cycle,
  };
}
export type Answers = ReturnType<typeof interview>;
export type Session = {
  id: string;
  day: string;
  age: number;
  answers: Answers;
  requests: number;
  orders: number;
  followed: number;
  matched: number;
  linked: number;
  price: number;
  stock: number;
  attempts: number;
  blocked: number;
};
export async function latest(db: PoolClient, day: string) {
  return (
    (
      await db.query<Session>(
        `with m as (select *, (started at time zone app.business_tz())::date d from public.store_interviews where seller_id=app.current_seller_id() and started<app.day_start($1::date+1) order by started desc limit 1),
 sales as materialized (select v.id,v.purchased_at,v.subtotal-v.discount_amount cash from m join public.v_valid_invoices v using(seller_id)
 where v.status='completed' and v.purchased_at>=m.started and v.purchased_at<app.day_start($1::date+1) and v.purchased_at<=now()),
 asks as materialized (select i.* from m join public.inquiries i using(seller_id) where i.created_at>=m.started and i.created_at<app.day_start($1::date+1)),
 linked as (select s.* from sales s where exists(select from asks i where i.converted_invoice_id=s.id and i.created_at<=s.purchased_at))
 select m.id,m.answers,m.d::text as "day",$1::date-m.d age,
 (select count(*)::int from sales) orders,(select count(*)::int from linked) matched,(select coalesce(sum(cash),0)::float8 from linked) linked,
 (select count(*)::int from asks) requests,(select count(*)::int from asks where followed_up_at<app.day_start($1::date+1)) followed,
 (select count(*)::int from asks where outcome='out_of_stock') stock,(select count(*)::int from asks where outcome='too_expensive') price,
 w.* from m cross join lateral (select count(*) filter(where result='done')::int attempts,count(*) filter(where result='blocked')::int blocked from public.shop_work where seller_id=m.seller_id and opened>=m.started and closed<app.day_start($1::date+1)) w`,
        [day],
      )
    ).rows[0] ?? null
  );
}
export function decide(s: Session): { job: Job; why: string } {
  const a = s.answers;
  const step = (job: Job, why: string) => ({ job, why });
  if (s.age >= Math.max(30, a.cycle ?? 0) || s.blocked >= 2)
    return step('review', 'با مالک نتیجه را مرور و جلسه را به‌روز کن.');
  if (a.barrier === 'full') return step('review', 'ظرفیت پر است. ابتدا یک خدمت یا کالای کم‌سود را بررسی کن.');
  if (s.stock >= 2 && s.stock > s.price)
    return step('stock', 'ناموجودی تکرار شده. جایگزین موجود را امتحان کن.');
  if (s.price >= 2 && s.price > s.stock)
    return step('offer', 'قیمت چند بار مانع بوده. دو انتخاب با قیمت روشن پیشنهاد بده.');
  if (s.requests > s.matched && s.followed < s.requests)
    return step('quote', 'درخواست باز داریم. موعد تصمیم بعدی را با مشتری هماهنگ کن.');
  if (!s.orders && !s.requests && (a.barrier === 'reach' || a.visits === 0 || s.age >= 3)) {
    if (s.attempts >= 2)
      return step(
        'review',
        'دو اقدام بدون مراجعه ثبت شده. قبل از تکرار، پیشنهاد و کانال را با فروشنده بررسی کن.',
      );
    if (s.attempts || a.channel === 'referral')
      return step('intro', 'با یک همکار مکمل برای اولین معرفی رایگان هماهنگ کن.');
    return step(
      'display',
      a.channel === 'web'
        ? 'عکس، قیمت و روش سفارش را در صفحه فروش منتشر کن.'
        : 'نمونه، قیمت و روش سفارش را جایی بگذار که مشتری ببیند.',
    );
  }
  if (s.orders && a.barrier === 'reach')
    return step('source', 'اولین خرید ثبت شد. راه آشنایی مشتری را برای تکرار روش موفق مشخص کن.');
  if (a.model === 'credit') return step('terms', 'شرایط مصوب و توان پرداخت را با مشتری مرور کن.');
  if (a.slow)
    return step(s.requests ? 'quote' : 'intro', 'خرید زمان می‌برد. معرفی و موعد تصمیم را دنبال کن.');
  if (a.barrier === 'stock') return step('stock', 'برای کالای ناموجود جایگزین آماده کن.');
  if (a.barrier === 'convert')
    return step('offer', 'تبدیل پایین یک فرضیه است. دو انتخاب متناسب با بودجه نشان بده.');
  if (a.barrier === 'return' || a.model === 'booking')
    return step('booking', 'برای مراجعه بعدی با رضایت مشتری وقت بگذار.');
  return step('basket', 'هنگام خرید، یک مکمل مرتبط با قیمت شفاف معرفی کن.');
}
export async function recordMeeting(db: PoolClient, day: string, version: string, form: FormData) {
  const a = interview(form);
  await db.query('select pg_advisory_xact_lock(hashtextextended(app.current_seller_id()::text,86))');
  const previous = await latest(db, day);
  if ((previous?.id ?? '') !== version) throw Error('جلسه تغییر کرده. صفحه را تازه کن.');
  if (form.get('start') === 'yes') {
    form.set('barrier', a.barrier);
    if (!String(form.get('agreed') ?? '').trim() && String(form.get('desired') ?? '').trim())
      throw Error('خواسته مالک را با او بررسی و مبلغ توافق‌شده را وارد کن.');
    await saveLaunch(db, day, form);
  }
  await db.query('insert into public.store_interviews(answers) values($1)', [a]);
}
