import { draft, quality, auditSession } from './discovery.ts';
import { appointments, type Visit } from './appointments.ts';
import { observation } from './cycle.ts';
import { evaluate, advice, obstacle } from './cycle.ts';
import { automatic, kit, paths } from './start.ts';
import { latest, decide, type Session } from './interview.ts';
import { launchReady, launch, opportunity, type Launch } from '../acquisition/launch.ts';
import type { PoolClient } from 'pg';

// The team sees a fixed script, never an owner's journal or a free-text customer record.
export const work = {
  basket: [
    'فروش مکمل',
    'یک مکمل مرتبط با خرید بعدی و قیمتش را پیشنهاد بده. اگر خرید، در همان فاکتور ثبت کن.',
    'فاکتور چندقلمی',
  ],
  display: [
    'اولین مراجعه',
    'یک نمونه موجود با قیمت و راه سفارش جلوی دید مشتری بگذار. اولین درخواست یا فروش را ثبت کن.',
    'درخواست یا فروش',
  ],
  setup: [
    'راه‌اندازی ثبت',
    'با فروشگاه مشخص کن چه کسی فروش یا درخواست را در صندوق ثبت می‌کند. یک مورد واقعی را با او مرور کن.',
    'اولین ثبت واقعی',
  ],
  capture: ['ثبت فروش', 'فروش بعدی را همان موقع ثبت کن. نام و شماره اجباری نیست.', 'فاکتور معتبر'],
  listen: [
    'دلیل نخریدن',
    'از یک نفر بپرس «چی مدنظرت بود که پیدا نکردی؟» دلیل را در «مشتری نخرید؟» ثبت کن.',
    'درخواست ثبت‌شده',
  ],
  stock: [
    'کالای ناموجود',
    'اگر کالایی نبود، یک جایگزین موجود نشان بده. اگر نپسندید، ناموجودی را ثبت کن.',
    'درخواست ناموجود',
  ],
  fit: [
    'سایز یا مدل',
    'دو مدل موجود در سایز مشتری نشان بده. اگر مناسب نبود، سایز درخواستی را ثبت کن.',
    'درخواست ثبت‌شده',
  ],
  budget: [
    'انتخاب طلا',
    'بپرس «وزن کمتر کمکت می‌کنه یا مدل دیگه؟» یک مدل موجود نشان بده. اگر نخرید دلیلش را ثبت کن.',
    'فروش یا درخواست',
  ],
  terms: [
    'مانع خرید اقساطی',
    'دو گزینه متناسب با بودجه را با قسط و پیش‌پرداخت مصوب نشان بده. شرایط را تغییر نده.',
    'درخواست ثبت‌شده',
  ],
  quote: [
    'موعد تصمیم',
    'برای یک سفارش مردد بپرس «چه روزی نتیجه رو بپرسیم؟» موعد توافقی را به مسئول پیگیری بده.',
    'پیگیری ثبت‌شده',
  ],
  booking: [
    'نوبت بعدی',
    'زمان نیاز بعدی را بپرس. با اجازه مشتری در پیگیری درخواست، موعد بعدی را ثبت کن.',
    'موعد ثبت‌شده',
  ],
  source: [
    'مسیر آشنایی',
    'از یک مشتری تازه بپرس «از کجا با ما آشنا شدی؟» موقع ثبت فروش منبع را فقط اگر می‌دانی انتخاب کن.',
    'مشتری با منبع مشخص',
  ],
  offer: [
    'گزینه جایگزین',
    'یک گزینه موجود و ارزان‌تر نشان بده و تفاوتش را توضیح بده. اگر نخرید علت را ثبت کن.',
    'فروش یا درخواست',
  ],
  intro: [
    'معرفی محلی',
    'با یک همکار مکمل برای یک معرفی بدون هزینه هماهنگ کن. از فروشنده بخواه منبع آشنایی را بپرسد.',
    'مشتری معرفی‌شده',
  ],
  review: [
    'مرور نتیجه',
    'با فروشنده یک مورد بی‌نتیجه را مرور کن. اگر راه قبلی جواب نداده یک گزینه دیگر انتخاب کن.',
    'پیگیری یا فروش',
  ],
  handoff: [
    'رفع توقف',
    'با مسئول فروش هماهنگ کن. اگر ثبت در صندوق ممکن نیست، دسترسی و اتصال دستگاه را بررسی کن.',
    'شروع دوباره ثبت',
  ],
} as const;
export type Job = keyof typeof work;
export type Target = 'support' | 'counter';
export const guideOnly = (k: Job) => ['setup', 'review', 'handoff', 'intro'].includes(k);
export const groups = ['نیاز به رسیدگی فوری', 'نیاز به راهبری', 'تازه‌وارد', 'در حال اجرا و پایش'];
export const stages = [
  'شروع ثبت',
  'شناخت مشتری',
  'انتخاب مانع',
  'اجرای یک کار',
  'دیدن نتیجه',
  'اصلاح مسیر',
  'پایش فروش',
];
export type Entry = {
  confirmed?: boolean;
  branchScope?: string | null;
  appointment?: string | null;
  meetingId?: string | null;
  reviewDays?: number;
  reviewDay?: string;
  instruction?: string | null;
  id: string;
  task: Job;
  target: Target;
  result: 'done' | 'blocked' | 'replace' | null;
  age: number;
  since: string;
  closedDay: string | null;
};
export type Facts = {
  branchCompare?: { current: number; prior: number };
  visit?: Visit;
  dueVisits?: number;
  nextVisit?: string;
  successDays?: number;
  refDays?: number;
  sourceDays?: number;
  contactDays?: number;
  followDays?: number;
  bookingDays?: number;
  session?: Session | null;
  trial?: Launch | null;
  afterBasket?: number;
  afterBasketDays?: number;
  afterBookings?: number;
  owners?: number;
  trade: string;
  mode: string;
  age: number;
  staff: number;
  orders: number;
  requests: number;
  days: number;
  lost: number;
  price: number;
  stale: number;
  todo: number;
  matched: number;
  afterSales: number;
  observedRevenue?: number | null;
  afterRequests: number;
  afterStock: number;
  afterSources: number;
  afterRefs: number;
  afterFollow: number;
  afterMatch: number;
};
export function suitable(f: Facts): Job {
  if (/credit|installment|اقساط/.test(f.trade)) return 'terms';
  if (/gold|jewel|طلا/.test(f.trade)) return 'budget';
  if (/fashion|پوشاک/.test(f.trade)) return 'basket';
  if (/grocery|سوپر/.test(f.trade)) return f.lost ? 'stock' : 'basket';
  if (/beauty|salon|آرایش/.test(f.trade)) return 'booking';
  if (/cafe|restaurant|رستوران/.test(f.trade)) return 'basket';
  if (
    /home|furniture|service|project|مبل|خدمات/.test(f.trade) ||
    ['rare', 'project', 'once'].includes(f.mode)
  )
    return 'quote';
  return 'display';
}
export function signal(k: Job, f: Facts) {
  switch (k) {
    case 'basket':
      return f.afterBasket ?? 0;
    case 'booking':
      return f.afterBookings ?? 0;
    case 'capture':
      return f.afterSales;
    case 'source':
      return f.afterSources;
    case 'intro':
      return f.afterRefs;
    case 'stock':
      return f.afterStock;
    case 'terms':
    case 'fit':
    case 'listen':
      return f.afterRequests;
    case 'quote':
      return f.afterFollow;
    case 'review':
      return f.afterSales + f.afterFollow;
    default:
      return f.afterSales + f.afterRequests;
  }
}
export function planRoad(f: Facts, last: Entry | undefined, failures: number, day: string) {
  const canSell = !!(f.staff || (f.session && f.owners));
  const empty = !f.orders && !f.requests;
  const active = !!last && !last.result;
  const evidence =
    last?.meetingId && observation(last.task, f.session?.answers)
      ? Number(!!last.confirmed)
      : last
        ? last.task === 'booking' &&
          last.appointment &&
          last.closedDay &&
          last.reviewDay &&
          last.closedDay <= last.reviewDay
          ? Math.max(1, signal(last.task, f))
          : signal(last.task, f)
        : 0;
  const stalled =
    (active && last.age >= (last.meetingId ? (last.reviewDays ?? 7) : 2) && !evidence) ||
    (!last && empty && f.age >= 3) ||
    (!empty && f.stale >= 7);
  const recent = last?.closedDay === day;
  const repeated = failures >= 2;
  const route = opportunity(
    f.trial,
    f.lost,
    f.price,
    ['rare', 'once', 'project'].includes(f.mode) || /gold|credit|home|طلا|اقساط/.test(f.trade),
  );
  const gap: Job =
    route ??
    (f.price >= 2 && f.price > f.lost ? 'offer' : f.lost >= 2 && f.lost > f.price ? 'stock' : suitable(f));
  let next: Job = !canSell
    ? 'setup'
    : f.todo
      ? 'quote'
      : empty
        ? gap
        : !route && !f.orders && f.requests
          ? 'offer'
          : gap;
  let stage = empty ? 0 : f.days < 2 ? 1 : 2;
  let rank = empty ? 2 : 1;
  let reason = empty
    ? 'هنوز فروش یا درخواستی ثبت نشده. یک مورد واقعی کافی است.'
    : f.todo
      ? 'درخواست مشتری منتظر پاسخ است.'
      : gap === 'offer'
        ? 'مانع قیمت بیشتر ثبت شده.'
        : f.lost >= 2 && gap === 'stock'
          ? 'چند درخواست ناموجود ثبت شده.'
          : 'با یک کار کوچک وضعیت را روشن کن.';
  if (!canSell) {
    reason = 'کارمند فعالی برای صندوق پیدا نشد. اول مسئول ثبت را مشخص کن.';
    rank = 1;
  }
  if (f.orders >= 1 && !f.todo && f.days >= 3 && !last && Math.max(f.price, f.lost) < 2) {
    stage = 6;
    rank = 3;
    reason = 'ثبت فروش جریان دارد. فعلاً نیازی به دخالت نیست.';
  }
  if (last) {
    if (active) {
      stage = evidence ? 4 : 3;
      rank = 3;
      next = last.task;
      reason = evidence
        ? 'نشانه عملی ثبت شده. نتیجه اجرا را از مسئول کار بگیر.'
        : 'کار در جریان است. کار دیگری اضافه نکن.';
      if (last.target === 'support') rank = 1;
    } else if (last.result === 'done' && evidence) {
      const enough = f.days >= 3 && f.orders > 0;
      stage = enough ? 6 : 4;
      rank = f.todo || (!recent && !enough) ? 1 : 3;
      reason = enough
        ? 'ثبت فروش جریان دارد. روند فروش و درخواست‌ها را دنبال کن.'
        : 'یک نشانه ثبت شد. هنوز برای نتیجه‌گیری درباره رشد زود است.';
      if (!enough && next === last.task && f.staff) next = next === 'basket' ? 'display' : 'basket';
    } else if (last.result === 'done' && last.age < 2) {
      stage = 4;
      rank = 3;
      reason = 'انجام کار گزارش شده. هنوز شاهدی از صندوق نداریم.';
    } else {
      stage = 5;
      rank = 1;
      reason = 'اجرای قبلی مانع داشت یا نتیجه‌ای ثبت نشد. راه دیگری را امتحان کن.';
      if (next === last.task) next = f.staff ? (next === 'display' ? 'basket' : 'display') : 'handoff';
    }
  }
  if (f.trial && !f.trial.expired && !active && canSell && !f.todo && !recent) {
    if (route && !failures && last?.result !== 'replace' && (last?.task !== route || route === 'review'))
      next = route;
    if (route === 'review' || f.trial.behind || !last) {
      rank = 1;
      reason =
        route === 'review'
          ? 'ظرفیت، هزینه و نتیجه فروش را پیش از اقدام تازه بررسی کن.'
          : f.trial.behind
            ? 'فروش ثبت‌شده از برنامه عقب است. کامل بودن ثبت‌ها را بررسی کن.'
            : 'برای کم کردن فاصله تا هدف، یک اقدام را امتحان کن.';
    }
  }
  const meeting = f.session;
  if (meeting && !active && !recent && !f.todo) {
    const pick = decide(meeting);
    const limited =
      f.trial &&
      !f.trial.expired &&
      (!f.trial.gap || f.trial.barrier === 'full' || (f.trial.profit != null && f.trial.profit < 0));
    next = limited ? 'review' : pick.job;
    reason = limited ? 'قبل از ادامه، فروش و سود را با مالک مرور کن.' : pick.why;
    if (
      !limited &&
      f.trial &&
      !f.trial.expired &&
      !meeting.answers.slow &&
      next === 'basket' &&
      paths(meeting.answers, f.trial).attainable === false
    ) {
      next = 'review';
      reason = 'تعداد مراجعه برای این هدف کافی نیست. مبلغ سبد یا مسیر جذب را با مالک بازبینی کن.';
    }
    if (last?.result === 'done' && last.task === next && !evidence && meeting.attempts >= 2) {
      next = 'review';
      reason = 'دو اقدام ثبت شده ولی برای تکرار کار آخر نشانه کافی نداریم. روش یا پیشنهاد را تغییر بده.';
    }
    if (last?.result === 'blocked' && next === last.task) {
      next = 'review';
      reason = 'مانع اجرای قبلی را رفع کن.';
    }
    if (!guideOnly(next) && !canSell) {
      next = 'setup';
      reason = 'اول مسئول ثبت فروش را مشخص کن.';
    }
    rank = 1;
  }
  if ((stalled && (!meeting || active)) || repeated || (active && last.target === 'counter' && !canSell)) {
    rank = 0;
    reason = repeated
      ? 'دو مانع در هفته اخیر ثبت شد. با فروشگاه صحبت کن.'
      : 'جریان ثبت یا اجرای کار متوقف شده. مسئول و اتصال صندوق را بررسی کن.';
    if (!active) {
      next = 'handoff';
      stage = 5;
    }
  }
  if (active && last && last.age >= (last.reviewDays ?? 7)) {
    rank = 0;
    reason = 'مهلت بررسی تمام شده. وضعیت کار را با مسئول اجرا روشن کن.';
  }
  if (f.todo && rank === 3) {
    rank = 1;
    reason = 'یک یا چند درخواست منتظر پاسخ است. قبل از کار تازه، پیگیری را بررسی کن.';
  }
  const decision = evaluate(f, last, evidence);
  if (decision && !active && (!f.todo || decision === 'due')) {
    next = 'review';
    reason = advice[decision];
    rank =
      decision === 'wait' || decision === 'commercial'
        ? 3
        : decision === 'stop' || decision === 'due'
          ? 0
          : 1;
    stage = decision === 'stop' || decision === 'adjust' ? 5 : 4;
  }
  if (f.dueVisits) {
    rank = 0;
    if (!active) {
      reason = advice.due;
      next = 'quote';
    }
  }
  return { f, last, active, stage, rank, next, reason, evidence, recent, decision };
}
export async function currentWork(db: PoolClient, day: string) {
  return (
    await db.query<Entry>(
      `select id,task,target,result,to_jsonb(shop_work)->>'branch_scope' "branchScope",(to_jsonb(shop_work)->>'outcome_confirmed')::boolean confirmed,to_jsonb(shop_work)->>'appointment' appointment,to_jsonb(shop_work)->>'meeting_id' "meetingId",coalesce((to_jsonb(shop_work)->>'review_days')::int,7) "reviewDays",
 ((opened at time zone app.business_tz())::date+coalesce((to_jsonb(shop_work)->>'review_days')::int,7))::text "reviewDay",to_jsonb(shop_work)->>'instruction' instruction,$1::date-(opened at time zone app.business_tz())::date age,
 (opened at time zone app.business_tz())::date::text since,(closed at time zone app.business_tz())::date::text "closedDay"
 from public.shop_work where seller_id=app.current_seller_id() order by opened desc,id desc limit 1`,
      [day],
    )
  ).rows[0];
}
export async function road(db: PoolClient, day: string) {
  const access = (
    await db.query(
      'select app.claimed_membership_role() who,app.shop_guide() guide,app.support_may_enter_data() edit',
    )
  ).rows[0];
  if (access.who !== 'owner' && !access.guide) return null;
  const previous = await currentWork(db, day);
  // A prior closed task must not keep an inactive shop green indefinitely.
  const last = previous?.result && !previous.meetingId && previous.age >= 30 ? undefined : previous;
  const f = (
    await db.query<Facts & { failures: number }>(
      `
 with cfg as (select app.current_seller_id() sid,app.day_start($1::date-29) lo,
 (select opened from public.shop_work where seller_id=app.current_seller_id() and id=$2::uuid) start),
 sales as materialized (select v.id,v.purchased_at,v.customer_id,v.created_at,v.purchased_at>=lo recent,v.subtotal-v.discount_amount cash,c.acquisition_channel,
 ($4::text is null or v.id in(select invoice_id from public.discovery_receipts($4))) and v.created_at>=start and v.purchased_at>=start and v.purchased_at<start+make_interval(days=>$3::int) as happened
 from cfg join public.v_valid_invoices v on v.seller_id=sid left join public.customers c on c.id=v.customer_id and c.seller_id=sid and c.erased_at is null and c.created_at>=start
 where v.status='completed' and v.purchased_at<=now() and (v.purchased_at>=lo
 or (v.purchased_at>=start and v.purchased_at<start+make_interval(days=>$3::int)))),
 asks as materialized (select i.*,$4::text is null and created_at>=start and created_at<start+make_interval(days=>$3::int) as happened,
 $4::text is null and followed_up_at>=start and followed_up_at<start+make_interval(days=>$3::int) as contacted
 from cfg join public.inquiries i on i.seller_id=sid where i.created_at<=now() and (i.created_at>=lo or i.followed_up_at>=lo
 or (i.created_at>=start and i.created_at<start+make_interval(days=>$3::int))
 or (i.followed_up_at>=start and i.followed_up_at<start+make_interval(days=>$3::int)))),
 stats as (select count(*) filter(where recent)::int orders,count(distinct (purchased_at at time zone app.business_tz())::date) filter(where recent)::int days,
 count(*) filter(where happened and (select count(distinct it.product_id) from public.invoice_items it where it.invoice_id=sales.id)>1)::int "afterBasket",
 count(distinct (purchased_at at time zone app.business_tz())::date) filter(where happened and (select count(distinct it.product_id) from public.invoice_items it where it.invoice_id=sales.id)>1)::int "afterBasketDays",
 count(distinct (purchased_at at time zone app.business_tz())::date) filter(where happened and acquisition_channel='referral')::int "refDays",
 count(distinct (purchased_at at time zone app.business_tz())::date) filter(where happened and acquisition_channel is not null)::int "sourceDays",
 max(purchased_at) filter(where recent) sale,sum(cash) filter(where happened)::float8 "observedRevenue", count(*) filter(where happened)::int "afterSales",
 count(distinct customer_id) filter(where happened and acquisition_channel is not null)::int "afterSources",
 count(distinct customer_id) filter(where happened and acquisition_channel='referral')::int "afterRefs" from sales),
 leads as (select count(*) filter(where i.created_at>=lo)::int requests,max(i.created_at) filter(where i.created_at>=lo) ask,
 count(*) filter(where i.created_at>=lo and i.outcome='out_of_stock')::int lost,
 count(*) filter(where i.created_at>=lo and i.outcome='too_expensive')::int price,
 count(distinct v.id) filter(where i.created_at>=lo)::int matched,
 count(distinct (i.created_at at time zone app.business_tz())::date) filter(where i.happened)::int "contactDays",
 count(distinct (i.followed_up_at at time zone app.business_tz())::date) filter(where i.contacted)::int "followDays",
 count(distinct (i.created_at at time zone app.business_tz())::date) filter(where i.happened and exists(select from public.hub_contacts h where h.inquiry_id=i.id and h.seller_id=i.seller_id and h.due is not null and h.stage<>'lost'))::int "bookingDays",
 count(*) filter(where i.happened and exists(select from public.hub_contacts h where h.inquiry_id=i.id and h.seller_id=i.seller_id and h.due is not null and h.stage<>'lost'))::int "afterBookings",
 count(*) filter(where i.happened)::int "afterRequests" , count(*) filter(where i.happened and i.outcome='out_of_stock')::int "afterStock",
 count(*) filter(where i.contacted)::int "afterFollow",count(distinct v.id) filter(where (i.happened or i.contacted) and v.happened)::int "afterMatch"
 from cfg,asks i left join sales v on v.id=i.converted_invoice_id and v.purchased_at>=i.created_at)
 select coalesce(nullif(b.industry_key,'other'),s.industry,'other') trade,h.growth_mode mode,
 $1::date-(s.created_at at time zone app.business_tz())::date age,
 (select count(*)::int from public.seller_members m where m.seller_id=sid and m.role='owner' and m.status='active') owners,
 (select count(*)::int from public.seller_members m where m.seller_id=sid and m.role='staff' and m.status='active') staff,
 (select count(*)::int from public.shop_work w where w.seller_id=sid and result='blocked' and opened>=app.day_start($1::date-6)) failures,
 (select count(*)::int from public.v_acquisition_followup where pending and due<=$1) todo,
 $1::date-(greatest(sale,ask) at time zone app.business_tz())::date stale,stats.*,leads.*
 from cfg join public.sellers s on s.id=sid left join public.business_profiles b on b.seller_id=sid
 left join public.hub_rules h on h.seller_id=sid cross join stats cross join leads`,
      [day, last?.id ?? null, last?.reviewDays ?? 7, last?.branchScope ?? null],
    )
  ).rows[0];
  if (!f) return null;
  const allowed =
    (await launchReady(db)) &&
    (access.who === 'owner' ||
      (
        await db.query(
          `select 1 from public.seller_members where seller_id=app.current_seller_id() and user_id=app.current_user_id() and status='active' and role='support' and not(support_blocks && ARRAY['goal','finance','reports','sales','tasks'])`,
        )
      ).rowCount === 1);
  const canLaunch =
    allowed &&
    !(
      await db.query(
        'select 1 from public.revenue_goals where seller_id=app.current_seller_id() and $1::date between month_start and month_end',
        [day],
      )
    ).rowCount;
  if (allowed) {
    f.session = await latest(db, day);
    if (f.session?.answers.branchScope)
      f.branchCompare = (
        await db.query(
          `select count(*) filter(where purchased_at>=app.day_start($2::date))::int as current,count(*) filter(where purchased_at<app.day_start($2::date))::int as prior from public.v_valid_invoices v join public.discovery_receipts($1) b on b.invoice_id=v.id where v.seller_id=app.current_seller_id() and v.purchased_at<=now() and v.status='completed' and purchased_at>=app.day_start($2::date-($3::date-$2::date+1)) and purchased_at<app.day_start($3::date+1)`,
          [f.session.answers.branchScope, f.session.day, day],
        )
      ).rows[0];
    const visits = await appointments(db, day);
    f.visit = visits.find((v) => v.id === last?.id);
    f.dueVisits = visits.filter((v) => v.late).length;
    f.nextVisit = visits.find((v) => v.active)?.due;
    f.todo += f.dueVisits;
    if (last?.task === 'booking' && f.visit?.matched)
      f.successDays = (
        await db.query(
          `select count(distinct (v.purchased_at at time zone app.business_tz())::date)::int n from public.work_followups e join public.shop_work w on w.seller_id=e.seller_id and w.id=e.work_id join public.store_interviews m on m.id=w.meeting_id and m.seller_id=w.seller_id join public.v_valid_invoices v on v.seller_id=e.seller_id and v.id=e.invoice_id where e.seller_id=app.current_seller_id() and v.status='completed' and v.purchased_at>=app.day_start($1::date-89) and v.purchased_at<app.day_start($1::date+1) and m.answers->>'product'=$2`,
          [day, f.session?.answers.product],
        )
      ).rows[0].n;
    if (last?.confirmed && last.meetingId)
      f.successDays = (
        await db.query(
          `select count(distinct (w.closed at time zone app.business_tz())::date)::int n from public.shop_work w join public.store_interviews m on m.id=w.meeting_id and m.seller_id=w.seller_id where w.seller_id=app.current_seller_id() and w.task=$1 and w.result='done' and w.outcome_confirmed and w.branch_scope is not distinct from $4::text and w.closed>=app.day_start($2::date-89) and w.closed<app.day_start($2::date+1) and m.answers->>'product'=$3`,
          [last.task, day, f.session?.answers.product, last.branchScope ?? null],
        )
      ).rows[0].n;
  }
  if (canLaunch) f.trial = await launch(db, day);
  const editing = allowed && !!access.guide && access.edit;
  const pendingDraft = editing ? await draft(db, f.session?.id ?? '') : null;
  const branches: string[] = editing
    ? (await db.query('select name from public.discovery_branches()')).rows.map((b) => b.name)
    : [];
  return {
    pendingDraft,
    branches,
    allowed,
    canLaunch,
    ...planRoad(f, last, f.failures, day),
    edit: !!access.guide && access.edit,
    day,
  };
}
export type Road = NonNullable<Awaited<ReturnType<typeof road>>>;

export async function assignWork(db: PoolClient, r: Road, job: Job) {
  const target = guideOnly(job) ? 'support' : 'counter';
  if (!r.edit || r.active || !Object.hasOwn(work, job)) throw Error('اجازه واگذاری کار وجود ندارد.');
  const s = r.f.session;
  if (r.pendingDraft) throw Error('ابتدا پیش‌نویس را تکمیل کن.');
  if (
    s?.answers.guided &&
    (quality(s.answers).phase !== 'completed' || s.answers.action !== job || r.next !== job || s.conflict)
  )
    throw Error('واگذاری با توافق معتبر جلسه هماهنگ نیست.');
  if (target === 'counter' && !r.f.staff && !(s && r.f.owners)) throw Error('مسئول فروش فعالی وجود ندارد.');
  if (s && target === 'counter') {
    const error = obstacle(s.answers, job);
    if (error) throw Error(error);
    if (s.answers.version93 && (job !== r.next || r.decision || s.conflict || s.answers.action !== job))
      throw Error('اقدام را با نتیجه و توافق جلسه هماهنگ کنید.');
  }
  if (s?.answers.version93 && r.decision) throw Error('پیش از واگذاری بعدی، مرور جلسه را ثبت کنید.');
  const message = s ? kit(s.answers, job) : null;
  const result = s
    ? await db.query(
        'insert into public.shop_work(task,target,instruction,meeting_id,review_days,branch_scope) values($1,$2,$3,$4,$5,$6) on conflict do nothing',
        [job, target, message, s.id, s.answers.reviewDays ?? 7, s.answers.branchScope || null],
      )
    : await db.query('insert into public.shop_work(task,target) values($1,$2) on conflict do nothing', [
        job,
        target,
      ]);
  if (result.rowCount && s?.answers.guided) await auditSession(db, s.answers, 'running', s.id);
  return !!result.rowCount;
}
export async function dispatch(db: PoolClient, day: string) {
  await db.query('select pg_advisory_xact_lock(hashtextextended(app.current_seller_id()::text,86))');
  const r = await road(db, day);
  if (!r || !automatic(r)) return false;
  return assignWork(db, r, r.next);
}
