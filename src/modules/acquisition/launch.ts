import type { PoolClient } from 'pg';
import { toLatinDigits } from '../../lib/digits.mjs';
export const kinds = { new: 'تازه‌تأسیس', existing: 'باسابقه، بدون فایل', limited: 'سابقه محدود' };
export const barriers = {
  unknown: 'هنوز مشخص نیست',
  reach: 'مراجعه کم یا صفر',
  convert: 'می‌آیند ولی نمی‌خرند',
  basket: 'مبلغ خرید پایین',
  return: 'مشتری برنمی‌گردد',
  stock: 'کالا کم می‌آوریم',
  full: 'ظرفیت فروش بیشتر نداریم',
};
export function estimate(form: FormData, observedTicket: number | null = null) {
  const kind = String(form.get('kind')),
    barrier = String(form.get('barrier'));
  if (!Object.hasOwn(kinds, kind) || !Object.hasOwn(barriers, barrier))
    throw Error('وضعیت فروشگاه را انتخاب کن.');
  function number(name: string, max = 1e13) {
    const s = toLatinDigits(String(form.get(name) ?? '')).trim();
    if (!s) return null;
    if (!/^(?:[0-9]+|[0-9]{1,3}(?:[,٬][0-9]{3})+)$/.test(s))
      throw Error('مبلغ را به تومان و با عدد صحیح بنویس.');
    const n = Number(s.replace(/[,٬]/g, ''));
    if (n <= 0 || n > max) throw Error('مقدار وارد شده خارج از محدوده است.');
    return n;
  }
  const duration=number('duration',365)??30;
  if(duration<30)throw Error('دوره باید بین ۳۰ تا ۳۶۵ روز باشد.');
  const baseline = kind === 'new' ? null : number('baseline'),
    desired = number('desired'),
    days = number('days',duration),
    buyers = number('buyers', 100000),
    ticket = number('ticket') ?? (kind === 'limited' ? observedTicket : null),
    cost = number('cost'),
    margin = number('margin', 100);
  const capacity = days && buyers && ticket ? days * buyers * ticket : null;
  if (capacity && capacity > 1e13) throw Error('تعداد خرید یا مبلغ را بررسی کن.');
  const breakeven = cost && margin ? Math.ceil((cost * 100) / margin) : null;
  const current =
    toLatinDigits(String(form.get('purchases') ?? '')).trim() === '0' ? null : number('purchases', 100000);
  const reference =
    baseline ?? (kind !== 'new' && current && ticket && days ? current * ticket * days : null);
  const agreed = number('agreed');
  const candidate = agreed ?? desired ?? reference;
  if (agreed && capacity && agreed > capacity)
    throw Error('هدف توافقی بیشتر از ظرفیت است. عدد قابل اجرا را با مالک مرور کن.');
  if (!candidate)
    throw Error('فروش معمول یا یک هدف عملیاتی وارد کن. ظرفیت و نقطه سربه‌سر برای تعیین هدف کافی نیستند.');
  if(agreed&&barrier==='full'&&reference&&agreed>reference)throw Error('ظرفیت پر است. ابتدا مبلغ خرید یا ظرفیت را با مالک بازبینی کن.');
  const target = Math.min(
    candidate,
    capacity ?? candidate,
    barrier === 'full' && reference ? reference : candidate,
  );
  if (target > 1e13) throw Error('مبلغ هدف را بررسی کن.');
  return { duration,openDays:days,kind, barrier, target, baseline: reference, capacity, desired, breakeven, ticket };
}
export async function saveLaunch(db: PoolClient, day: string, form: FormData) {
  // The average can estimate basket size, never full-month traffic from a partial file.
  const observed =
    form.get('kind') === 'limited'
      ? (
          await db.query(
            `select case when count(*)>=3 then round(avg(subtotal-discount_amount))::float8 end ticket
  from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at>=app.day_start($1::date-29)
  and purchased_at<app.day_start($1::date+1) and purchased_at<=now() and subtotal>discount_amount`,
            [day],
          )
        ).rows[0].ticket
      : null;
  const x = estimate(form, observed);
  await db.query('select pg_advisory_xact_lock(hashtextextended(app.current_seller_id()::text,86))');
  const result = await db.query(
    `insert into public.launch_goals(kind,barrier,target,baseline,capacity,desired,breakeven,ticket,duration,open_days)
 select $1,$2,$3,$4,$5,$6,$7,$8,$10,$11 where $9::date=(now() at time zone app.business_tz())::date
 and not exists(select from public.revenue_goals where seller_id=app.current_seller_id() and $9::date between month_start and month_end)
 and not exists(select from public.launch_goals where seller_id=app.current_seller_id() and started+duration>$9::date)
 on conflict do nothing`,
    [x.kind, x.barrier, x.target, x.baseline, x.capacity, x.desired, x.breakeven, x.ticket, day,x.duration,x.openDays],
  );
  if (!result.rowCount) throw Error('روز تغییر کرده یا هدف فعال است. صفحه را تازه کن.');
}
type Row = Omit<ReturnType<typeof estimate>, 'kind' | 'barrier'> & {
  slow?: boolean;
  started: string;
  ends: string;
  elapsed: number;
  barrier: keyof typeof barriers;
  actual: number;
  orders: number;
  profit: number | null;
  days: number;
  kind: keyof typeof kinds;
};
export function progress(r: Row) {
  const duration=r.duration??30;
  const gap=Math.max(0,r.target-r.actual),left=Math.max(1,duration+1-r.elapsed);
  const businessLeft=r.openDays?Math.max(1,Math.ceil(r.openDays*left/duration)):null;
  const review =
    r.elapsed >= duration
      ? 'مرور دوره و تعیین هدف بعدی'
      : r.elapsed >= 14
        ? 'بررسی ظرفیت و اصلاح روش فروش'
        : r.elapsed >= 7
          ? 'مقایسه فروش ثبت‌شده با برآورد اولیه'
          : r.elapsed >= 3
            ? 'بررسی کامل بودن ثبت فروش'
            : null;
  const avg = r.orders >= 3 && r.actual > 0 ? r.actual / r.orders : r.ticket;
  return {
    ...r,
    gap,
    left,
    review,
    businessLeft,daily:Math.ceil(gap/(businessLeft??left)),
    extra: avg && r.baseline != null ? Math.ceil(Math.max(0, r.target - r.baseline) / avg) : null,
    behind: !r.slow && r.elapsed >= 7 && r.actual < (r.target * (r.elapsed - 1)) / duration,
    expired: r.elapsed > duration,
  };
}
export type Launch = ReturnType<typeof progress>;
// During a rolling upgrade the goals page must stay readable, even before these migrations.
export async function launchReady(db: PoolClient):Promise<boolean>{
 return (await db.query(`select to_regclass('public.revenue_goals') is not null
 and to_regclass('public.launch_goals') is not null and to_regclass('public.store_interviews') is not null and to_regclass('public.trade_checks') is not null as ready`)).rows[0].ready;
}
export async function launch(db: PoolClient, day: string) {
  if(!(await launchReady(db)))return null;
  const row = (
    await db.query<Row>(
      `with g as (select * from public.launch_goals where seller_id=app.current_seller_id() and started<=$1::date
 and not exists(select from public.revenue_goals where seller_id=app.current_seller_id() and $1::date between month_start and month_end)
 order by started desc limit 1)
 select coalesce((select (answers->>'slow')::boolean from public.store_interviews m where m.seller_id=g.seller_id and m.started<app.day_start(least(g.started+g.duration,$1::date+1)) order by m.started desc limit 1),false) slow,g.started::text,g.duration,g.open_days as "openDays",(g.started+g.duration-1)::text ends,$1::date-g.started+1 elapsed,kind,barrier,target::float8,baseline::float8,desired::float8,
 breakeven::float8,capacity::float8,ticket::float8,s.* from g cross join lateral (
 select coalesce(sum(v.subtotal-v.discount_amount),0)::float8 actual,count(*)::int orders,
 count(distinct (v.purchased_at at time zone app.business_tz())::date)::int days,
 case when bool_and(v.net_profit is not null and exists(select from public.invoice_items i where i.invoice_id=v.id)
 and not exists(select from public.invoice_items i where i.invoice_id=v.id and coalesce(i.cost_price,0)<=0)) then sum(v.net_profit)::float8 end profit
 from public.v_valid_invoices v where v.seller_id=g.seller_id and v.status='completed' and v.purchased_at>=app.day_start(g.started)
 and v.purchased_at<app.day_start(least(g.started+g.duration,$1::date+1)) and v.purchased_at<=now()) s`,
      [day],
    )
  ).rows[0];
  return row ? progress(row) : null;
}
export function opportunity(g: Launch | null | undefined, stock: number, price: number, slow: boolean) {
  if (!g || g.expired) return null;
  if (!g.gap || g.barrier === 'full' || (g.profit != null && g.profit < 0)) return 'review';
  if (g.barrier === 'reach' && !g.orders) return 'display';
  if (stock >= 2 && stock > price) return 'stock';
  if (price >= 2 && price > stock) return 'offer';
  if (g.behind && !g.orders) return 'display';
  switch (g.barrier) {
    case 'return':
      return slow ? 'intro' : 'booking';
    case 'convert':
      return 'offer';
    case 'reach':
      return 'intro';
    case 'basket':
      return 'basket';
    case 'stock':
      return 'stock';
    default:
      return g.behind ? 'basket' : null;
  }
}
