import { auditSession, draft, quality, signature } from './discovery.ts';
import { failedBefore, readyToAct } from './cycle.ts';
import { priceBridge } from '../acquisition/value.ts';
import type { State } from './start';
import type { PoolClient } from 'pg';

import { saveLaunch } from '../acquisition/launch.ts';
import type { Job } from './road';
import { interview, type Answers } from './intake.ts';
export { interview, models, channels, budgets, type Answers } from './intake.ts';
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
 sales as materialized (select v.id,v.purchased_at,v.customer_id,v.subtotal-v.discount_amount cash,v.purchased_at>=m.started and (nullif(m.answers->>'branchScope','') is null or v.id in(select invoice_id from public.discovery_receipts(m.answers->>'branchScope'))) fresh
 from m join public.v_valid_invoices v using(seller_id)
 where v.status='completed' and v.purchased_at>=m.origin and v.purchased_at<app.day_start($1::date+1) and v.purchased_at<=now()),
 asks as materialized (select i.*,i.created_at>=m.started and nullif(m.answers->>'branchScope','') is null fresh from m join public.inquiries i using(seller_id) where i.created_at>=m.origin and i.created_at<app.day_start($1::date+1)),
 linked as (select s.* from sales s where exists(select from asks i where i.converted_invoice_id=s.id and i.created_at<=s.purchased_at)),
 recent as (select * from sales where fresh),
 checks as (select state,day from public.trade_checks where seller_id=app.current_seller_id() and day between $1::date-1 and $1::date order by day desc,checked desc limit 1)
 select m.id,m.answers,m.d::text as "day",$1::date-m.d age,meetings,(origin at time zone app.business_tz())::date::text "firstDay",
 (select state from checks) state,(m.d+case when m.answers->>'reviewDays' ~ '^([1-9]|1[0-9]|2[0-8])$' then (m.answers->>'reviewDays')::int else 7 end)::text "reviewDay",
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
  if (a.guided && quality(a).phase !== 'completed')
    return { job: 'review', why: 'توافق و شواهد جلسه را بازبینی کن.' };
  if (a.guided && a.action === 'review')
    return {
      job: 'review',
      why:
        a.economy === 'cash' || a.priority === 'cash'
          ? 'یک فاکتور، هزینه متغیر و زمان دریافت پول را کنار هم بررسی کن.'
          : a.economy === 'stock' || a.priority === 'stock'
            ? 'یک کالای مانده و یک درخواست تأمین‌نشده را مقایسه کن.'
            : 'با یک نمونه واقعی، علت و مانع اجرا را بررسی کن.',
    };
  const result = propose(s);
  if (['handoff', 'review'].includes(result.job)) return result;
  if (a.readiness === 'blocked' || a.stockLimit || a.restriction)
    return { job: 'handoff', why: 'قبل از واگذاری، زمان، موجودی، محدودیت یا مسئول را با مالک روشن کنید.' };
  if (a.priority === 'cash' || a.cause === 'cash')
    return {
      job: 'review',
      why: 'آخرین فروش را با فاکتور، هزینه و مبلغ وصول‌شده تطبیق دهید. تا روشن شدن نقدینگی، جذب بیشتر را پیشنهاد نکنید.',
    };
  if (a.priority === 'team' || a.cause === 'capacity')
    return {
      job: 'review',
      why: 'از مسئول بخواهید یک سفارش را مرحله به مرحله نشان دهد. محل توقف و راه رفع آن را ثبت کنید.',
    };
  if (
    a.guided &&
    !s.conflict &&
    !s.pending &&
    a.action !== 'none' &&
    !s.priceOnly &&
    !s.stock &&
    !s.price &&
    !s.state
  )
    return { job: a.action, why: 'اقدام متناسب با دغدغه و شواهد جلسه را تا موعد مرور اجرا کنید.' };
  if (a.cause && a.cause !== 'unknown' && (a.proof === 'guess' || (a.version93 && (!a.example || !a.reason))))
    return {
      job: 'review',
      why: 'علت هنوز فرضیه است. یک مورد واقعی را با مشتری یا دفتر تطبیق دهید و شاهد را ثبت کنید.',
    };
  if (s.conflict) return { job: 'review', why: 'اختلاف برداشت و داده را با یک نمونه واقعی روشن کنید.' };
  if (
    a.confirmed &&
    a.action !== 'none' &&
    a.action !== result.job &&
    !a.changed &&
    a.action !== 'capture' &&
    a.action !== 'listen' &&
    a.cause === 'unknown'
  )
    return { job: 'review', why: 'روش انتخابی با تشخیص فعلی فرق دارد. دلیل این تغییر را در توافق بنویسید.' };
  const candidate = a.confirmed && a.action !== 'none' ? a.action : result.job;
  if (failedBefore(a, candidate) && !a.changed)
    return { job: 'review', why: 'روش قبلی نتیجه نداده است. علت و تغییر این بار را مشخص کنید.' };
  if (
    a.confirmed &&
    a.action !== 'none' &&
    a.action !== result.job &&
    (s.pending || s.price >= 2 || s.stock >= 2 || s.state === 'none' || s.state === 'visited')
  )
    return { job: 'review', why: 'شواهد تازه با توافق اولیه متفاوت است. پیش از واگذاری، روش را مرور کنید.' };
  if (!s.pending && a.proof !== 'guess') {
    const map: Partial<Record<Answers['cause'], Job>> = {
      stock: 'stock',
      price: a.model === 'credit' ? 'terms' : 'offer',
      trust: 'listen',
      traffic: 'display',
      follow: 'booking',
      mix: 'basket',
    };
    const job = map[a.cause];
    if (job && a.confirmed && a.action !== 'none' && a.action !== job && !a.changed)
      return {
        job: 'review',
        why: 'شاهد جلسه و اقدام انتخابی با هم نمی‌خوانند. علت تغییر روش را با مالک روشن کنید.',
      };
    if (a.confirmed && a.action !== 'none')
      return { job: a.action, why: 'اقدام مورد توافق مالک را تا موعد مرور اجرا و نتیجه را ثبت کنید.' };

    if (job)
      return failedBefore(a, job) && !a.changed
        ? { job: 'review', why: 'روش قبلی را بدون تغییر تکرار نکنید.' }
        : { job, why: 'براساس شاهد جلسه، این اقدام را در مقیاس محدود آزمایش کنید.' };
  }
  if (a.confirmed && a.action !== 'none')
    return { job: a.action, why: 'اقدام مورد توافق مالک را تا موعد مرور اجرا و نتیجه را ثبت کنید.' };
  if (
    a.historyGood &&
    a.historyGood !== 'none' &&
    a.barrier === 'unknown' &&
    !s.pending &&
    !s.state &&
    !failedBefore(a, a.historyGood)
  )
    return { job: a.historyGood, why: 'روش موفق قبلی را با شرایط امروز تطبیق دهید.' };
  return result;
}
function propose(s: Session): { job: Job; why: string } {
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
  if (a.version93 && a.evidence === 'convert' && a.proof === 'guess' && !s.orders && !s.requests)
    return step(
      'review',
      'یک روز برای تشخیص علت کافی نیست. نمونه دیگری از همان کانال و زمان تصمیم مشتری را بررسی کنید.',
    );
  if (s.conflict && !s.orders && !s.requests && a.visits !== 0)
    return step(
      'review',
      'نظر مالک، مشاهده مربی یا اعداد با هم نمی‌خوانند. یک نوبت مراجعه و خرید را قبل از تغییر روش بشمار.',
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
  if (a.barrier === 'return' || a.model === 'periodic' || a.model === 'booking')
    return step('booking', 'برای زمان نیاز بعدی، با اجازه مشتری موعد پیگیری ثبت کن.');
  if (a.model === 'credit') return step('terms', 'شرایط مصوب و توان پرداخت را با مشتری مرور کن.');
  if (a.slow)
    return step(s.requests ? 'quote' : 'intro', 'خرید زمان می‌برد. معرفی و موعد تصمیم را دنبال کن.');
  if (a.barrier === 'stock') return step('stock', 'برای کالای ناموجود جایگزین آماده کن.');
  if (a.barrier === 'convert')
    return step('offer', 'تبدیل پایین یک فرضیه است. دو انتخاب متناسب با بودجه نشان بده.');

  if (a.barrier === 'unknown')
    return step(
      'capture',
      'با اولین فروش واقعی شروع کن. مبلغ را ثبت کن، اگر فقط درخواست بود همان درخواست را ثبت کن.',
    );
  return step('basket', 'هنگام خرید، یک مکمل مرتبط با قیمت شفاف معرفی کن.');
}
export async function recordMeeting(db: PoolClient, day: string, version: string, form: FormData) {
  const a = interview(form);
  if (a.nextMeeting || a.nextTime) {
    if (
      !/^\d{4}-\d{2}-\d{2}$/.test(a.nextMeeting) ||
      !Number.isFinite(Date.parse(a.nextMeeting)) ||
      new Date(a.nextMeeting).toISOString().slice(0, 10) !== a.nextMeeting ||
      a.nextMeeting < day ||
      !/^([01]\d|2[0-3]):[0-5]\d$/.test(a.nextTime)
    )
      throw Error('برای قرار بعد، روز شمسی معتبر و ساعت تهران را با هم بنویسید.');
  }
  if (!a.guided && a.version93 && (a.confirmed || a.auto) && (!readyToAct(a) || !a.test))
    throw Error(
      'برای توافق، دغدغه، نتیجه، اقدام، مسئول، آمادگی، روش ثبت و شرط تغییر را بنویسید و تأیید مالک را علامت بزنید.',
    );
  if (
    !a.guided &&
    a.version93 &&
    a.confirmed &&
    a.action !== 'none' &&
    failedBefore(a, a.action) &&
    !a.changed
  )
    throw Error('پیش از تکرار روش ناموفق، تغییر این بار را بنویسید.');
  if (Buffer.byteLength(JSON.stringify(a)) > 12000)
    throw Error('پاسخ‌های متنی طولانی است. نکات اصلی را کوتاه‌تر بنویس.');
  await db.query('select pg_advisory_xact_lock(hashtextextended(app.current_seller_id()::text,86))');
  const previous = await latest(db, day);
  if ((previous?.id ?? '') !== version) throw Error('جلسه تغییر کرده. صفحه را تازه کن.');
  if (
    a.version93 &&
    (
      await db.query(
        'select 1 from public.shop_work where seller_id=app.current_seller_id() and result is null',
      )
    ).rowCount
  )
    throw Error('ابتدا نتیجه کار باز یا توقف آن را ثبت کنید.');
  if (a.guided) {
    const current = await draft(db, version);
    if ((current?.id ?? '') !== String(form.get('draftId') ?? ''))
      throw Error('پیش‌نویس تغییر کرده است. صفحه را تازه کن.');
    if (
      a.branchScope &&
      !(await db.query('select 1 from public.discovery_branches() where name=$1', [a.branchScope])).rowCount
    )
      throw Error('شعبه انتخابی صندوق فعال ندارد.');
    a.reviewRequired = !!(
      previous?.answers.guided &&
      (
        await db.query(
          'select 1 from public.shop_work where seller_id=app.current_seller_id() and meeting_id=$1 and result is not null',
          [previous.id],
        )
      ).rowCount
    );
    const final = form.get('intent') === 'final' || form.get('start') === 'yes';
    if (!final || form.get('seal') !== signature(form)) {
      a.confirmed = false;
      a.auto = false;
    }
    const q = quality(a);
    if (!final || q.phase !== 'completed' || !a.confirmed) {
      a.confirmed = false;
      a.auto = false;
      const fields = Object.fromEntries(
        ['baseline', 'agreed', 'desired', 'cost', 'margin', 'kind'].map((k) => [
          k,
          String(form.get(k) ?? '').slice(0, 40),
        ]),
      );
      await db.query(
        `insert into public.discovery_drafts(base,answers) values($1,$2)
    on conflict(seller_id,author) do update set base=excluded.base,answers=excluded.answers,id=excluded.id,saved=excluded.saved`,
        [version || null, { parsed: a, fields }],
      );
      await auditSession(db, a, quality(a).phase);
      return false;
    }
    if (previous && a.reviewRequired) await auditSession(db, previous.answers, 'reviewed', previous.id);
    await db.query(
      'delete from public.discovery_drafts where seller_id=app.current_seller_id() and author=app.current_user_id()',
    );
  }
  if (form.get('start') === 'yes') {
    form.set('barrier', a.barrier);
    if (!String(form.get('agreed') ?? '').trim() && String(form.get('desired') ?? '').trim())
      throw Error('خواسته مالک را با او بررسی و مبلغ توافق‌شده را وارد کن.');
    await saveLaunch(db, day, form);
  }
  const inserted = await db.query('insert into public.store_interviews(answers) values($1) returning id', [
    a,
  ]);
  if (a.guided) await auditSession(db, a, 'completed', inserted.rows[0].id);
  return true;
}
