import { opportunity, type Launch } from './launch.ts';
import type { PoolClient } from 'pg';
import type { Model } from './adaptive';
import type { Limits } from '../../lib/growth-target';

export const trades = {
  fashion: 'پوشاک',
  grocery: 'مواد غذایی',
  beauty: 'آرایشی و بهداشتی',
  perfume: 'عطریات',
  salon: 'آرایشگاه',
  cafe: 'کافه و رستوران',
  gold: 'طلا و جواهر',
  home: 'مبلمان',
  service: 'خدمات',
  project: 'پروژه‌ای',
  credit: 'فروش اقساطی',
  other: 'سایر',
};
export const concerns = {
  unsure: 'فعلاً نمی‌دانم',
  reach: 'مشتری کم دارم',
  convert: 'می‌آیند ولی نمی‌خرند',
  return: 'برنمی‌گردند',
  margin: 'سود کم است',
};
export const tasks = {
  basket: [
    'همراه خرید بعدی، یک کالای مکملِ مرتبط با قیمت روشن پیشنهاد بده. فروش واقعی را در همان فاکتور ثبت کن.',
    1,
    '/sell',
    'ثبت فروش',
  ],
  listen: [
    'از یک مراجعه‌کننده بپرس «چی مدنظرت بود که پیدا نکردی؟» اگر نخرید، دلیلش را در صندوق بزن.',
    1,
    '/sell#missed',
    'ثبت درخواست',
  ],
  source: [
    'از یک خریدار بپرس «از کجا با ما آشنا شدی؟» اگر پرونده دارد، منبع جذب را آنجا ثبت کن.',
    1,
    '/customers',
    'پرونده مشتری',
  ],
  display: [
    'یک نمونه از کار یا کالایت را همراه قیمت و راه سفارش جلوی دید مشتری بگذار و اولین تماس را ثبت کن.',
    1,
    '/inquiries',
    'ثبت درخواست جدید',
  ],
  offer: [
    'اگر قیمت مانع بود، یک گزینه ارزان‌تر با تفاوت مشخص نشان بده. قبل از تخفیف نظر مشتری را بپرس.',
    1,
    '/sell#missed',
    'ثبت نتیجه مراجعه',
  ],
  margin: [
    'بهای خرید یک قلم پرفروش را با آخرین فاکتور تأمین‌کننده مقایسه کن. اگر فرق دارد بهای جدید را ثبت کن.',
    3,
    '/products',
    'بررسی کالاها',
  ],
  review: [
    'یک درخواست قبلی را نگاه کن. برای مانع خرید آن یک راه‌حل کم‌هزینه انتخاب کن.',
    3,
    '/inquiries',
    'دیدن درخواست‌ها',
  ],
  record: [
    'فروش بعدی را همان موقع در صندوق ثبت کن. اگر هنوز کالا نداری از همان صفحه اضافه کن.',
    1,
    '/sell',
    'ثبت فروش',
  ],
  visit: [
    'موقع تسویه، زمان مناسب مراجعه بعدی را از مشتری بپرس و فقط با موافقت او قرار بگذار.',
    1,
    '/inquiries',
    'ثبت درخواست',
  ],
  partner: [
    'یک همکار مکمل پیدا کن و برای معرفی دوطرفه، یک پیشنهاد بدون هزینه آماده کن.',
    5,
    '/acquisition/outreach',
    'برنامه معرفی',
  ],
  stock: [
    'یک مورد ناموجود را پیدا کن. قبل از خرید موجودی، ببین یک جایگزین موجود نیاز مشتری را برطرف می‌کند؟',
    1,
    '/sell#missed',
    'ثبت کالای درخواستی',
  ],
  quote: [
    'از مشتری مردد بپرس چه زمانی تصمیم می‌گیرد. موعد توافق‌شده را کنار درخواستش ثبت کن.',
    1,
    '/acquisition/hub#leads',
    'دیدن پیگیری‌ها',
  ],
} as const;
type Key = keyof typeof tasks;
type Trade = keyof typeof trades;
type Pref = { trade: Trade; concern: keyof typeof concerns; minutes: number };
type Event = { age: number; task: Key; result: 'done' | 'later' | 'blocked' };
const kits: Record<Trade, [Key, string]> = {
  fashion: ['basket', 'کنار لباس انتخابی یک مکمل هماهنگ با قیمت مشخص نشان بده. اگر خرید، همان‌جا ثبت کن.'],
  grocery: ['basket', 'کنار خرید بعدی یک قلم مکمل موردنیاز مشتری را با قیمت روشن پیشنهاد بده.'],
  beauty: ['basket', 'از مشتری درباره کاربرد و بودجه بپرس و دو محصول موجود را با حجم و قیمت مشخص مقایسه کن.'],
  perfume: ['basket', 'خانواده رایحه دلخواه را بپرس و دو عطر موجود را با غلظت، حجم و قیمت مشخص مقایسه کن.'],
  salon: ['visit', 'بعد از خدمت، یک زمان خالی برای نوبت بعد پیشنهاد بده و فقط با موافقت مشتری ثبت کن.'],
  cafe: ['basket', 'کنار سفارش بعدی یک نوشیدنی یا خوراکی متناسب با قیمت مشخص پیشنهاد بده.'],
  gold: [
    'quote',
    'از کسی که قیمت گرفت بپرس «برای تصمیم، وزن کمتر کمکت می‌کنه یا دیدن مدل دیگه؟» درخواست را ثبت کن.',
  ],
  home: ['quote', 'از یک مشتری مردد ابعاد فضا و زمان تصمیم را بپرس و کنار درخواستش ثبت کن.'],
  service: ['quote', 'برای یک برآورد قیمت، زمان مورد انتظار انجام کار را بپرس و ثبت کن.'],
  project: ['quote', 'برای یک درخواست، زمان تصمیم و قدم بعدی را با مشتری مشخص کن.'],
  credit: ['offer', 'دو گزینه موجود با پیش‌پرداخت و قسط مصوب را کنار هم نشان بده. شرایط را تغییر نده.'],
  other: ['display', tasks.display[0]],
};
function known(m: Model): Trade {
  const s = m.trade ?? '';
  if (Object.hasOwn(trades, s) && s !== 'other') return s as Trade;
  for (const [key, re] of [
    ['gold', /طلا|جواهر|jewel/],
    ['fashion', /پوشاک|لباس/],
    ['home', /مبل|furniture/],
    ['credit', /اقساط/],
    ['salon', /آرایشگاه|سالن زیبایی/],
    ['perfume', /عطر|ادکلن|پرفیوم/],
    ['beauty', /آرایشی|بهداشتی|مراقبت پوست/],
    ['cafe', /کافه|رستوران/],
    ['grocery', /سوپر|خواربار/],
    ['service', /خدمات/],
  ] as const)
    if (re.test(s)) return key;
  return m.mode === 'project' ? 'project' : 'other';
}
type Facts = {
  days: number;
  orders: number;
  leads: number;
  followed: number;
  stock: number;
  price: number;
  age: number;
  today: number;
};
export function firstMonth(
  m: Model,
  f: Facts,
  pref: Pref | undefined,
  events: Event[],
  limits: Limits,
  hasGoal: boolean,
  trial?: Launch | null,
) {
  // Never force a mature store back through onboarding after a quiet month.
  if (
    !trial &&
    ((m.orders >= 12 && m.span >= 7 && (f.days >= 7 || m.span > 30)) ||
      (!m.thin && m.orders > 0 && m.span >= 30))
  )
    return null;
  const fixed = known(m);
  const trade = fixed === 'other' ? (pref?.trade ?? fixed) : fixed;
  const concern = pref?.concern ?? 'unsure';
  const time = Math.min(pref?.minutes ?? 3, limits.minutes ?? Infinity);
  const age = trial ? trial.elapsed - 1 : Math.max(f.age, Math.min(m.span, 30));
  const slow =
    ['project', 'rare', 'once'].includes(m.mode) || ['project', 'home', 'gold', 'credit'].includes(trade);
  const [first, copy] = kits[trade];
  const stage =
    age < 3
      ? 'اولین فرصت فروش'
      : age < 7
        ? 'ثبت فروش و تقاضا'
        : age < 14
          ? 'آزمون جذب'
          : age < 21
            ? 'پیگیری فرصت‌ها'
            : age < 30
              ? 'مرور نتیجه'
              : 'ادامه با داده محدود';
  const priority: Key[] = [];
  const route = opportunity(trial, f.stock, f.price, slow);
  if (route === 'review') priority.push('margin');
  else if (route === 'booking') priority.push('visit');
  else if (route === 'intro') priority.push('partner', 'display');
  else if (route) priority.push(route);
  if (f.stock >= 2 && f.stock > f.price) priority.push('stock');
  if (f.price >= 2 && f.price > f.stock) priority.push('offer');
  if (age >= 21 && f.leads) priority.push('review');
  if (age >= 14 && f.leads > f.followed) priority.push('quote');
  if (age >= 7 && age < 14) priority.push('display', 'partner', 'source');

  if (concern === 'reach') priority.push('display', 'source');
  if (concern === 'margin') priority.push('margin');
  if (concern === 'return') priority.push(slow ? 'source' : 'visit');
  if (concern === 'convert') priority.push(slow ? 'quote' : 'offer');
  priority.push(first, 'display', 'basket', 'partner', 'record');
  const today = events.find((x) => x.age === 0);
  const key = today
    ? undefined
    : priority
        .filter((k) => route !== 'review' || k === 'margin')
        .find(
          (k) =>
            tasks[k][1] <= time &&
            (!limits.contacts || ['record', 'margin', 'display', 'review', 'stock'].includes(k)) &&
            !(k === 'record' && f.today) &&
            !events.some((e) => e.task === k && e.age <= (e.result === 'blocked' ? 7 : 2)),
        );
  const action = key
    ? {
        key,
        text: key === first && !route && f.price < 2 ? copy : tasks[key][0],
        minutes: tasks[key][1],
        href: tasks[key][2],
        label: tasks[key][3],
      }
    : null;
  return {
    action,
    today,
    stage,
    trade,
    fixed,
    concern,
    minutes: pref?.minutes ?? 3,
    f,
    hasGoal,
    ready: f.days >= 7 && f.orders >= 10,
    done: events.filter((x) => x.age < 30 && x.result === 'done').length,
    help: events.filter((x) => x.age < 7 && x.result === 'blocked').length >= 2,
  };
}
export async function readStart(
  db: PoolClient,
  day: string,
  m: Model,
  limits: Limits,
  goal: boolean,
  trial?: Launch | null,
) {
  if (!trial && m.orders >= 12 && m.span > 30) return null;
  const log = (
    await db.query<Event & Pref>(
      'select trade,concern,minutes,task,result,$1::date-day age from public.first_month where seller_id=app.current_seller_id() and day<=$1 order by day desc',
      [day],
    )
  ).rows;
  const f = (
    await db.query<Facts>(
      `
 with sales as (select (purchased_at at time zone app.business_tz())::date d from public.v_valid_invoices
 where seller_id=app.current_seller_id() and status='completed' and purchased_at>=app.day_start($1::date-29)
 and purchased_at<app.day_start($1::date+1) and purchased_at<=now()),
 asks as (select outcome,followed_up_at,created_at from public.inquiries where seller_id=app.current_seller_id()
 and created_at>=app.day_start($1::date-29) and created_at<app.day_start($1::date+1) and created_at<=now())
 select (select count(distinct d)::int from sales) days,(select count(*)::int from sales) orders,
 (select count(*)::int from sales where d=$1::date) today,
 count(*)::int leads,count(followed_up_at)::int followed,
 count(*) filter(where outcome='out_of_stock')::int stock,count(*) filter(where outcome='too_expensive')::int price,
 coalesce($1::date-(min(created_at) at time zone app.business_tz())::date,0) age from asks`,
      [day],
    )
  ).rows[0];
  f.age = Math.max(f.age, log.at(-1)?.age ?? 0);
  return firstMonth(
    known(m)==='beauty' && /عطر|ادکلن|پرفیوم|perfume/i.test((await db.query("select body->>'niche' niche from public.coach_reviews where seller_id=app.current_seller_id() and kind='profile'")).rows[0]?.niche??'') ? {...m,trade:'perfume'} : m,
    f,
    log.find((x) => x.concern),
    log.filter((x) => x.task),
    limits,
    goal,
    trial,
  );
}
