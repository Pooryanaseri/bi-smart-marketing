import type { PoolClient } from 'pg';
// Require complete coverage. A blank historical payment must not silently count as free.
export async function feeFor(db: PoolClient, start: string, end: string): Promise<number | null> {
  return (
    await db.query(
      `with p as (select $1::timestamptz lo,$2::timestamptz hi),
 slices as (select fee,extract(epoch from ends-starts) duration,
 extract(epoch from least(hi,ends)-greatest(lo,starts)) covered
 from public.store_term_costs,p where seller_id=app.current_seller_id() and starts<hi and ends>lo)
 select case when sum(covered)=(select extract(epoch from hi-lo) from p)
 then round(sum(fee*covered/duration))::float8 end fee from slices`,
      [start, end],
    )
  ).rows[0].fee;
}
export async function periodFee(db: PoolClient, day: string) {
  const { lo, hi } = (
    await db.query('select app.day_start($1::date-28) lo,app.day_start($1::date) hi', [day])
  ).rows[0];
  return feeFor(db, lo, hi);
}
// Two non-overlapping 4-week windows keep the same weekday composition.
// For the small store we show only observed, traceable first invoices.
export async function valueReport(db: PoolClient, day: string) {
  const periods = (
    await db.query<{
      period: number;
      orders: number;
      sales: number;
      gain: number | null;
      linked: number;
      first_sales: number;
      first_gain: number | null;
      missing: number;
    }>(
      `
with valid as materialized (
select i.id,i.customer_id,i.purchased_at,i.subtotal-i.discount_amount sale,i.net_profit,
row_number() over(partition by i.customer_id order by i.purchased_at,i.id) rn
from public.v_valid_invoices i where i.status='completed' and i.purchased_at<app.day_start($1::date)),
baskets as (
select i.*,case when i.purchased_at>=app.day_start($1::date-28) then 1 else 2 end period,
case when exists(select from public.invoice_items t where t.invoice_id=i.id)
 and not exists(select from public.invoice_items t where t.invoice_id=i.id and coalesce(t.cost_price,0)<=0) then net_profit end gain,
(i.rn=1 and i.customer_id is not null and exists(select from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 where q.customer_id=i.customer_id and q.created_at<=i.purchased_at and q.created_at>i.purchased_at-make_interval(days=>$2::int))) matched
from valid i where i.purchased_at>=app.day_start($1::date-56))
select period,count(*)::int orders,sum(sale)::float8 sales,
case when count(*)=count(gain) then sum(gain)::float8 end gain,count(*) filter(where gain is null)::int missing,
count(*) filter(where matched)::int linked,coalesce(sum(sale) filter(where matched),0)::float8 first_sales,
case when count(*) filter(where matched and gain is null)=0 then sum(gain) filter(where matched)::float8 end first_gain
from baskets group by period order by period`,
      [day, (await db.query('select app.purchase_window($1::date) w', [day])).rows[0].w],
    )
  ).rows;
  const costs = (
    await db.query<{ day: string; fee: number; extra: number }>(
      `select through_day::text as day,fee::float8 fee,extra::float8 extra from public.owner_value_costs
where through_day<$1::date order by through_day desc limit 12`,
      [day],
    )
  ).rows;
  const end = (await db.query('select ($1::date-1)::text d', [day])).rows[0].d as string;
  return {
    fee: await periodFee(db, day),
    progress: (await db.query(`
      with bounds as (select app.day_start($1::date-27) lo,least(now(),app.day_start($1::date+1)) hi)
      select
      (select count(*)::int from public.inquiries where created_at>=lo and created_at<hi) leads,
      (select count(*)::int from public.inquiries where followed_up_at>=lo and followed_up_at<hi) replies,
      (select count(*)::int from public.call_logs where outcome='messaged' and called_at>=lo and called_at<hi) messages,
      (select round(sum(fee*extract(epoch from least(hi,ends)-greatest(lo,starts))/extract(epoch from ends-starts)))::float8
       from public.store_term_costs where seller_id=app.current_seller_id() and starts<hi and ends>lo) known_fee
      from bounds`,[day])).rows[0],
    bridge: await priceBridge(db,day),
    periods: (await db.query<{end_day:string;due:number|null;received:number|null;mg:number|null}>(`
      select d::text end_day,due::float8,received::float8,mg::float8 from
      (values ($1::date-1),($1::date-29)) dates(d)
      left join public.owner_real_sales on through_day=d and seller_id=app.current_seller_id() order by d desc`,[day])).rows,
    current: periods.find((p) => p.period === 1),
    before: periods.find((p) => p.period === 2),
    costs,
    end,
    saved: costs.find((c) => c.day === end),
  };
}

// Compare completed, reconciled receipts over equal closed windows. Allocate header discounts
// proportionally, so amounts for matched + unmatched products cannot exceed paid revenue.
export async function priceBridge(db:PoolClient,day:string){
return (await db.query<{matched:number;price:number|null;volume:number|null;prior:number|null;recent:number|null}>(`
with lines as (
 select i.id,t.product_id,t.quantity q,i.subtotal-i.discount_amount paid,
 i.purchased_at>=app.day_start($1::date-28) recent,
 t.quantity*t.unit_price-coalesce(t.discount_amount,0) amount
 from public.v_valid_invoices i join public.invoice_items t on t.invoice_id=i.id and t.seller_id=i.seller_id
 where i.seller_id=app.current_seller_id() and i.status='completed' and i.purchased_at>=app.day_start($1::date-56)
 and i.purchased_at<app.day_start($1::date) and i.subtotal>i.discount_amount),
 checked as (select *,sum(amount) over(partition by id) total,bool_and(q>0 and amount>=0) over(partition by id) valid from lines),
 totals as (select product_id,sum(q) filter(where recent) q1,sum(q) filter(where not recent) q0,
 sum(amount::numeric*paid/total) filter(where recent) r1,sum(amount::numeric*paid/total) filter(where not recent) r0
 from checked where valid and product_id is not null and total>=paid group by product_id)
 select count(*)::int matched,round(sum(r1-q1*r0/q0))::float8 price,round(sum((q1-q0)*r0/q0))::float8 volume,
 round(sum(r0))::float8 prior,round(sum(r1))::float8 recent from totals where q0>0 and q1>0 and r0>0`,[day])).rows[0];
}
