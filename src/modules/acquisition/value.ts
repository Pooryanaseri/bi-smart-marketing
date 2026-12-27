import type { PoolClient } from 'pg';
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
    current: periods.find((p) => p.period === 1),
    before: periods.find((p) => p.period === 2),
    costs,
    end,
    saved: costs.find((c) => c.day === end),
  };
}
