import type { PoolClient } from 'pg';
import { diagnose, type Signal } from '../studio/brief.ts';
export async function signals(db: PoolClient) {
  const row = (
    await db.query<Signal & { city: string | null; category: string | null; interested: number }>(`
 with leads as (
 select distinct on(q.customer_id) q.customer_id,q.outcome,q.created_at,c.city,pc.name category
 from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 left join public.products p on p.id=q.product_id left join public.product_categories pc on pc.id=p.category_id
 where q.created_at>=now()-interval '37 days' and q.created_at<now()-interval '7 days'
 order by q.customer_id,q.created_at,q.id),
 sales as (select customer_id,min(purchased_at) bought from public.v_valid_invoices where status='completed' and purchased_at<=now() group by customer_id),
 eligible as (select l.*,coalesce(bought<created_at+interval '7 days',false) won from leads l left join sales using(customer_id) where bought is null or bought>=created_at),
 market as (select btrim(city) city,category,count(*)::int interested from eligible where nullif(btrim(city),'') is not null and category is not null and not won group by 1,2 having count(*)>=5 order by 3 desc,1,2 limit 1),
 traffic as (select count(*)::int views,count(*) filter(where opened)::int forms,count(inquiry_id)::int sent from public.hub_visits where started>=now()-interval '30 days')
 select * from traffic cross join (select count(*)::int people,count(*) filter(where won)::int buyers,
 count(*) filter(where not won and outcome='too_expensive')::int price,
 count(*) filter(where not won and outcome='out_of_stock')::int stock from eligible) totals left join market on true`)
  ).rows[0];
  return { ...row, ...diagnose(row) };
}
