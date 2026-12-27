import type { PoolClient } from 'pg';
import { diagnose, type Signal } from '../studio/brief.ts';
export async function signals(db: PoolClient) {
  const windowDays = Number((await db.query("select app.purchase_window((now() at time zone app.business_tz())::date) w")).rows[0].w);
  const row = (
    await db.query<
      Signal & {
        city: string | null;
        category: string | null;
        interested: number;
        total: number | null;
        outcome: string | null;
      }
    >(`
 with leads as (
 select distinct on(q.customer_id) q.customer_id,q.outcome,q.created_at,c.city,pc.name category
 from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 left join public.products p on p.id=q.product_id left join public.product_categories pc on pc.id=p.category_id
 where q.created_at>=now()-make_interval(days=>30+$1::int) and q.created_at<now()-make_interval(days=>$1::int)
 order by q.customer_id,q.created_at,q.id),
 sales as (select customer_id,min(purchased_at) bought from public.v_valid_invoices where status='completed' and purchased_at<=now() group by customer_id),
 eligible as (select l.*,coalesce(bought<created_at+make_interval(days=>$1::int),false) won from leads l left join sales using(customer_id) where bought is null or bought>=created_at),
 market as (select btrim(city) city,category,count(*)::int interested from eligible where nullif(btrim(city),'') is not null and category is not null and not won group by 1,2 having count(*)>=5 order by 3 desc,1,2 limit 1),
 counter as (select q.outcome,count(*)::int total from public.inquiries q where q.channel='in_store' and q.customer_id is null and q.created_at>=now()-interval '30 days' and q.outcome in ('too_expensive','out_of_stock') and q.status<>'converted' group by 1 having count(*)>=3 order by 2 desc,1 limit 1),
 traffic as (select count(*)::int views,count(*) filter(where opened)::int forms,count(inquiry_id)::int sent from public.hub_visits where started>=now()-interval '30 days')
 select * from traffic cross join (select count(*)::int people,count(*) filter(where won)::int buyers,
 count(*) filter(where not won and outcome='too_expensive')::int price,
 count(*) filter(where not won and outcome='out_of_stock')::int stock from eligible) totals left join market on true left join counter on true`,[windowDays])
  ).rows[0];
  const rec = diagnose(row);
  if (row.total && rec.issue === 'explore') {
    const price = row.outcome === 'too_expensive';
    return {
      ...row, windowDays,
      issue: price ? ('compare' as const) : ('substitute' as const),
      reason:
        row.total.toLocaleString('fa-IR') +
        ' درخواست حضوری بدون مشخصات مشتری با مانع ' +
        (price ? 'قیمت' : 'موجودی') +
        ' ثبت شد. محصول مرتبط را بررسی کن.',
    };
  }
  return { ...row, windowDays, ...rec };
}
