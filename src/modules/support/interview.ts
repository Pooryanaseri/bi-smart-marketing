import { priceBridge } from '../acquisition/value.ts';
import type { State } from './start';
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
  const duration = count('duration', 365) ?? 30;
  if (duration < 30) throw Error('دوره باید ۳۰ تا ۳۶۵ روز باشد.');
  const visits = count('visits'),
    purchases = count('purchases'),
    buyers = count('buyers'),
    days = count('days', duration),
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
  function note(key: string) {
    const value = String(form.get(key) ?? '').trim();
    if (value.length > 100) throw Error('هر پاسخ را در صد نویسه خلاصه کن.');
    return value;
  }
  const coach = form.has('coach') ? pick(form, 'coach', barriers) : 'unknown';
  const evidence: keyof typeof barriers =
    buyers != null && buyers === purchases
      ? 'full'
      : visits === 0
        ? 'reach'
        : !slow && visits != null && visits >= 10 && purchases != null && purchases * 5 < visits
          ? 'convert'
          : purchases != null && buyers != null && purchases < buyers && visits === purchases
            ? 'reach'
            : 'unknown';
  const barrier =
    reported === 'full' || coach === 'full'
      ? 'full'
      : evidence !== 'unknown'
        ? evidence
        : coach !== 'unknown'
          ? coach
          : reported;
  const conflict = new Set([coach, reported, evidence].filter((x) => x !== 'unknown')).size > 1;
  return {
    duration,
    coach,
    evidence,
    conflict,
    auto: form.get('auto') === 'yes',
    audience: note('audience'),
    need: note('need'),
    advantage: note('advantage'),
    competitor: note('competitor'),
    worked: note('worked'),
    failed: note('failed'),
    detail: note('detail'),
    complement: note('complement'),
    publicPrice: count('publicPrice', 1e13),
    source: note('source'),
    responsible: note('responsible'),
    stockLimit: note('stockLimit'),
    restriction: note('restriction'),
    peak: note('peak'),
    evidenceSource: note('evidenceSource'),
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
  store: string;
  link: string | null;
  activity: boolean;
  peakOrders: number;
  reviewDay: string;
  conflict: boolean;
  state: State | 'unverified' | null;
  priceOnly: boolean;
  multi: number;
  repeat: number;
  refs: number;
  bookings: number;
  firstDay: string;
  meetings: number;
  totalOrders: number;
  totalLinked: number;
  totalMatched: number;
  pending: number;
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
  const row = (
    await db.query<Session>(
      `with history as (select *, (started at time zone app.business_tz())::date d from public.store_interviews where seller_id=app.current_seller_id() and started<app.day_start($1::date+1)),
 m as (select *,min(started) over() origin,count(*) over()::int meetings from history order by started desc,id desc limit 1),
 sales as materialized (select v.id,v.purchased_at,v.customer_id,v.subtotal-v.discount_amount cash,v.purchased_at>=m.started fresh
 from m join public.v_valid_invoices v using(seller_id)
 where v.status='completed' and v.purchased_at>=m.origin and v.purchased_at<app.day_start($1::date+1) and v.purchased_at<=now()),
 asks as materialized (select i.*,i.created_at>=m.started fresh from m join public.inquiries i using(seller_id) where i.created_at>=m.origin and i.created_at<app.day_start($1::date+1)),
 linked as (select s.* from sales s where exists(select from asks i where i.converted_invoice_id=s.id and i.created_at<=s.purchased_at)),
 recent as (select * from sales where fresh),
 checks as (select state,day from public.trade_checks where seller_id=app.current_seller_id() and day between $1::date-1 and $1::date order by day desc,checked desc limit 1)
 select m.id,m.answers,m.d::text as "day",$1::date-m.d age,meetings,(origin at time zone app.business_tz())::date::text "firstDay",
 (select state from checks) state,(m.d+7)::text "reviewDay",
 (select coalesce(max(n),0)::int from (select count(*) n from recent group by (purchased_at at time zone app.business_tz())::date) by_day) "peakOrders",
 (select name from public.sellers where id=m.seller_id) store,
 (select '/s/'||code from public.storefront_settings where seller_id=m.seller_id and enabled) link,
 (exists(select from recent where purchased_at>=app.day_start($1::date-1)) or exists(select from asks where fresh and created_at>=app.day_start($1::date-1))) activity,
 (select count(*)::int from recent) orders,(select count(*)::int from linked where fresh) matched,(select coalesce(sum(cash),0)::float8 from linked where fresh) linked,
 (select count(*)::int from sales) "totalOrders",(select count(*)::int from linked) "totalMatched",(select coalesce(sum(cash),0)::float8 from linked) "totalLinked",
 (select count(*)::int from recent s where (select count(distinct product_id) from public.invoice_items where invoice_id=s.id)>1) multi,
 (select count(*)::int from recent s where exists(select from public.v_valid_invoices v where v.customer_id=s.customer_id and v.status='completed' and v.purchased_at<s.purchased_at and v.seller_id=m.seller_id)) repeat,
 (select count(*)::int from recent s join public.customers c on s.customer_id=c.id where c.acquisition_channel='referral' and c.created_at>=m.started and c.erased_at is null) refs,
 (select count(*)::int from asks i join public.hub_contacts h on h.inquiry_id=i.id where i.fresh and h.due is not null and h.stage<>'lost') bookings,
 (select count(*)::int from asks where fresh) requests,(select count(*)::int from asks where fresh and followed_up_at<app.day_start($1::date+1)) followed,
 (select count(*)::int from asks i join public.v_acquisition_followup f on f.id=i.id where f.pending) pending,
 (select count(*)::int from asks where fresh and outcome='out_of_stock') stock,(select count(*)::int from asks where fresh and outcome='too_expensive') price,
 w.* from m cross join lateral (select count(*) filter(where result='done')::int attempts,count(*) filter(where result='blocked')::int blocked from public.shop_work where seller_id=m.seller_id and opened>=m.started and closed<app.day_start($1::date+1)) w`,
      [day],
    )
  ).rows[0];
  if (!row) return null;
  row.conflict =
    !!row.answers.conflict ||
    (row.answers.buyers != null && row.peakOrders > row.answers.buyers) ||
    (row.answers.reported === 'reach' && (row.stock >= 3 || row.price >= 3));
  if (!row.activity && row.age >= 1 && (!row.state || row.state === 'recorded')) row.state = 'unverified';
  const b = row.orders ? await priceBridge(db, day) : null;
  row.priceOnly = !!(
    b &&
    b.matched &&
    b.recent != null &&
    b.prior != null &&
    b.recent > b.prior &&
    (b.volume ?? 1) <= 0
  );
  return row;
}
export function decide(s: Session): { job: Job; why: string } {
  const a = s.answers;
  const step = (job: Job, why: string) => ({ job, why });
  if (s.state === 'missing' || s.state === 'offline' || s.state === 'unverified')
    return step(
      'handoff',
      'اول ثبت فروش و همگام‌سازی صندوق را بررسی کن. هنوز نمی‌دانیم مراجعه کم بوده یا ثبت ناقص است.',
    );
  if (s.state === 'closed')
    return step('review', 'فروشگاه تعطیل بوده است. ارزیابی فروش را به روز کاری موکول کن.');
  if (s.pending > 0)
    return step('quote', 'از جلسه‌های قبلی یا فعلی درخواست باز داریم. موعد توافقی را بررسی کن.');
  if (a.buyers != null && s.peakOrders > a.buyers)
    return step(
      'review',
      'تعداد فاکتور یک روز از ظرفیت اعلامی بیشتر است. تعداد خریدار و فاکتور را تطبیق بده.',
    );
  if (s.conflict && !s.orders && !s.requests && a.visits !== 0)
    return step(
      'review',
      'نظر مالک، مشاهده پشتیبان یا اعداد با هم نمی‌خوانند. یک نوبت مراجعه و خرید را قبل از تغییر روش بشمار.',
    );
  if (s.age >= Math.max(a.duration ?? 30, a.cycle ?? 0) || s.blocked >= 2)
    return step('review', 'با مالک نتیجه را مرور و جلسه را به‌روز کن.');
  if (a.barrier === 'full') return step('review', 'ظرفیت پر است. ابتدا یک خدمت یا کالای کم‌سود را بررسی کن.');
  if (s.stock >= 2 && s.stock > s.price)
    return step('stock', 'ناموجودی تکرار شده. جایگزین موجود را امتحان کن.');
  if (s.price >= 2 && s.price > s.stock)
    return step('offer', 'قیمت چند بار مانع بوده. دو انتخاب با قیمت روشن پیشنهاد بده.');
  if (s.pending == null && s.requests > s.matched && s.followed < s.requests)
    return step('quote', 'درخواست باز داریم. موعد تصمیم بعدی را با مشتری هماهنگ کن.');
  if (s.priceOnly)
    return step(
      'review',
      'مبلغ اقلام مشترک بالا رفته اما مقدار بیشتر نشده. پیش از گسترش تبلیغ، تعداد خرید و بازگشت مشتری را بررسی کن.',
    );
  if (s.state === 'visited' && !a.slow)
    return step('offer', 'مراجعه داشتیم و خریدی ثبت نشده. یک جایگزین متناسب با بودجه نشان بده.');
  if (s.state === 'none' || (!s.orders && !s.requests && (a.barrier === 'reach' || a.visits === 0))) {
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
  if (a.barrier === 'unknown' && a.model !== 'repeat')
    return step(
      'capture',
      'با اولین فروش واقعی شروع کن. مبلغ را ثبت کن، اگر فقط درخواست بود همان درخواست را ثبت کن.',
    );
  return step('basket', 'هنگام خرید، یک مکمل مرتبط با قیمت شفاف معرفی کن.');
}
export async function recordMeeting(db: PoolClient, day: string, version: string, form: FormData) {
  const a = interview(form);
  if (Buffer.byteLength(JSON.stringify(a)) > 3990)
    throw Error('پاسخ‌های متنی طولانی است. نکات اصلی را کوتاه‌تر بنویس.');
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
