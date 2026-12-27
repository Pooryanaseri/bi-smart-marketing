import type { PoolClient } from 'pg';
export const modes = {
  cold: 'شروع یا سابقه ناکافی',
  frequent: 'خرید پرتکرار',
  regular: 'خرید دوره‌ای',
  rare: 'خرید کم‌تکرار',
  once: 'خرید عمدتاً یک‌باره',
  project: 'فروش پروژه‌ای',
};
export const occasions = {
  wedding: 'ازدواج',
  home: 'خرید خانه یا جابه‌جایی',
  birth: 'تولد فرزند',
  anniversary: 'سالگرد',
  business: 'شروع کسب‌وکار',
  graduation: 'فارغ‌التحصیلی',
  renovation: 'بازسازی',
};
export type Mode = keyof typeof modes;
export type Model = {
  mode: Mode;
  manual: Mode | null;
  trade: string;
  thin: boolean;
  orders: number;
  buyers: number;
  ticket: number | null;
  span: number;
  gap: number | null;
  eligible: number;
  repeats: number;
  seasoned: number;
  twice: number;
  linked: number;
  cycle: number;
};
export function acquisitionFirst(m: Model) {
  return ['rare', 'once', 'project', 'cold'].includes(m.mode);
}
export function approach(m: Model) {
  if (m.orders > 0 && m.linked * 2 < m.orders)
    return 'بیشتر فاکتورها بدون شناسه مشتری‌اند. از روی آن‌ها درباره بازگشت قضاوت نکن. منبع آشنایی را هنگام فروش بپرس.';
  if (!m.orders)
    return 'از یک همکار مکمل اجازه معرفی بگیر و یک پیشنهاد بدون هزینه منتشر کن. اولین استعلام را ثبت کن.';
  switch (m.mode) {
    case 'project':
      return 'زمان تصمیم و مبلغ پیشنهاد را مشخص کن. اول مذاکره سررسیدشده را جلو ببر.';
    case 'once':
      return 'بعد از رضایت خریدار امکان معرفی دوست را بررسی کن.';
    case 'rare':
      return 'روی تبدیل استعلام، معرفی و ارزش همان معامله تمرکز کن. فاصله طولانی به‌تنهایی نشانه رفتن مشتری نیست.';
    case 'cold':
      return 'هر متقاضی را جداگانه پیگیری کن. هنوز برای نتیجه‌گیری از درصد بازگشت داده کافی نداریم.';
    case 'frequent':
      return 'مشتریان نزدیک موعد خرید را بررسی کن و برای سبد فعلی یک مکمل مرتبط پیدا کن.';
    default:
      return 'زمان خرید بعدی را با فاصله واقعی خریدها بسنج و کنار آن تبدیل متقاضیان را بررسی کن.';
  }
}
export async function model(db: PoolClient, day: string): Promise<Model> {
  return (await db.query('select app.growth_model($1::date) m', [day])).rows[0].m;
}
export async function pipeline(db: PoolClient, day: string, end = day) {
  return (
    await db.query<{
      open: number;
      due: number;
      priced: number;
      face: number | null;
      inPeriod: number | null;
      ready: number;
      won: number;
      lost: number;
      median: number | null;
      typical: number | null;
      budgets: number;
      payment: number;
      receivable: number | null;
    }>(
      `
 with firsts as materialized (select v.customer_id,min(v.purchased_at) bought from public.v_valid_invoices v
 where v.status='completed' and v.customer_id is not null and v.purchased_at<app.day_start($1::date+1) and v.purchased_at<=now() group by 1),
 active as (select f.*,h.deal,h.budget,h.decision_on,h.barrier from public.v_acquisition_followup f
 join public.customers c on c.id=f.customer_id and c.erased_at is null left join public.hub_contacts h on h.inquiry_id=f.id
 left join firsts v on v.customer_id=f.customer_id where v.bought is null and f.stage<>'lost' and f.created_at<app.day_start($1::date+1)),
 recent as (select distinct on(q.customer_id) q.customer_id,q.created_at,v.bought,q.status,h.stage
 from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 left join public.hub_contacts h on h.inquiry_id=q.id left join firsts v on q.customer_id=v.customer_id
 where q.created_at>=app.day_start($1::date-179) and q.created_at<app.day_start($1::date+1) and (v.bought is null or q.created_at<=v.bought)
 order by q.customer_id,q.created_at desc,q.id desc),
 settled as (select count(bought)::int won,count(*) filter(where bought is null and (stage='lost' or status='closed'))::int lost,
 percentile_disc(.5) within group(order by floor(extract(epoch from bought-created_at)/86400))::int median from recent)
 select count(*)::int open,count(*) filter(where pending and due<=$1::date)::int due,count(deal)::int priced,
 sum(deal)::float8 face,sum(deal) filter(where decision_on between $1::date and $2::date)::float8 "inPeriod",
 count(*) filter(where stage='ready')::int ready,count(budget)::int budgets,
 case when count(budget)>=3 then percentile_disc(.5) within group(order by budget)::float8 end typical,
 count(*) filter(where barrier='payment')::int payment,
 (select sum(balance)::float8 from (select sum(l.debit-l.credit) balance from public.acc_lines l join public.acc_accounts a on a.id=l.account_id and a.kind='receivable' join public.acc_entries e on e.id=l.entry_id where l.customer_id is not null and e.entry_date<=$1::date group by l.customer_id having sum(l.debit-l.credit)>0) r) receivable,
 (select won from settled) won,(select lost from settled) lost,(select median from settled) median from active`,
      [day, end],
    )
  ).rows[0];
}
export type Pipeline = Awaited<ReturnType<typeof pipeline>>;
export async function advocates(db: PoolClient, day: string) {
  return (
    await db.query<{
      code: string;
      n: number;
      direct: number | null;
      introduced: number | null;
      wallet: number;
      points: number;
      repeat: number;
    }>(
      `
 with links as (select r.id,r.referrer_id sender,r.referee_id buyer from public.referral_logs r
 join public.customers cu on cu.id=r.referee_id and cu.erased_at is null
 join public.v_valid_invoices v on v.id=r.first_order_id and v.status='completed'
 where r.status='rewarded' and r.rewarded_at<app.day_start($1::date+1) and r.rewarded_at>=app.day_start($1::date-364)),
 people as (select sender id from links union select buyer from links),
 sales as (select v.customer_id,count(*) n,
 case when bool_and(v.net_profit is not null and exists(select from public.invoice_items it where it.invoice_id=v.id)
 and not exists(select from public.invoice_items it where it.invoice_id=v.id and coalesce(it.cost_price,0)<=0)) then sum(v.net_profit)::float8 end profit
 from public.v_valid_invoices v join people p on p.id=v.customer_id where v.status='completed' and v.purchased_at>=app.day_start($1::date-364) and v.purchased_at<app.day_start($1::date+1) group by v.customer_id),
 per_link as (select l.*,(select coalesce(sum(t.amount),0) from public.wallet_transactions t where t.source_entity_id=l.id and t.transaction_type='credit' and t.source_entity_type='referral') wallet,
 (select coalesce(sum(t.points),0) from public.loyalty_transactions t where t.source_entity_id=l.id and t.direction=1 and t.source_entity_type='system') points from links l)
 select c.code,count(*)::int n,d.profit direct,case when count(s.profit)=count(*) then sum(s.profit)::float8 end introduced,
 sum(l.wallet)::float8 wallet,sum(l.points)::float8 points,count(*) filter(where s.n>1)::int repeat
 from per_link l join public.customers c on c.id=l.sender and c.erased_at is null left join sales s on s.customer_id=l.buyer left join sales d on d.customer_id=l.sender
 group by c.id,c.code,d.profit order by count(*) desc,c.code limit 10`,
      [day],
    )
  ).rows;
}
