import type { PoolClient } from 'pg';
import type { Landing } from './guide.ts';
import { wilson } from '../../lib/acquisition-plan.ts';

type Credit = {
  label?: string;
  source: string;
  firsts: number;
  buyers: number;
  assists: number;
  sale: number;
  shared: number;
};
type Page = Landing & Credit & { active: boolean; requests: number; window_days: number };
type Trial = {
  name: string;
  mature: boolean;
  clean: boolean;
  nt: number;
  nc: number;
  bt: number;
  bc: number;
};

export function lift(x: Trial) {
  if (!x.mature || !x.clean || Math.min(x.nt, x.nc) < 30) return null;
  const t = wilson(x.nt, x.bt),
    c = wilson(x.nc, x.bc);
  return { baseline: x.bc / x.nc, delta: x.bt / x.nt - x.bc / x.nc, clear: t.lo > c.hi || c.lo > t.hi };
}

// Count each source once per buyer. Tie-breaking uses the recording ID, never the invoice amount.
const sales = `with sale as materialized (
select distinct on(v.customer_id) v.customer_id,v.purchased_at,v.id invoice,v.net_profit,v.subtotal-v.discount_amount amount
from public.v_valid_invoices v join public.customers c on c.id=v.customer_id and c.erased_at is null
where v.status='completed' and v.purchased_at<=now() order by v.customer_id,v.purchased_at,v.id)`;

export const eligibleTouches =
  sales +
  `,
 touches as materialized (
 select q.customer_id,q.id,q.created_at stamp,h.id page,
 coalesce(h.id::text,r.touch_channel,q.channel) source,coalesce(h.window_days,14) days
 from public.inquiries q join public.customers c on c.id=q.customer_id and c.erased_at is null
 left join public.storefront_requests r on r.inquiry_id=q.id left join public.hub_pages h on h.id=r.hub_page
 where q.created_at<=now()
 union all
 select g.customer_id,g.id,g.created_at,h.id,coalesce(h.id::text,'gift:'||l.kind),coalesce(h.window_days,14) from public.gift_claims g
 join public.gift_links l on l.id=g.link_id left join public.hub_pages h on h.incentive=l.id and h.seller_id=g.seller_id where g.status='gifted'
 union all
 select l.customer_id,l.id,l.sent_at,null,'campaign:'||m.id,m.attribution_window_days
 from public.campaign_logs l join public.campaigns m on m.id=l.campaign_id where l.sent_at is not null and l.status not in ('failed','suppressed','queued')
 ), eligible as (
 select t.*,s.amount,row_number() over(partition by t.customer_id order by stamp,id) first_rank,
 row_number() over(partition by t.customer_id order by stamp desc,id desc) last_rank
 from touches t join sale s using(customer_id)
 where stamp<=s.purchased_at and s.purchased_at<stamp+make_interval(days=>days)
 )`;

export async function attribution(db: PoolClient) {
  const [report] = (
    await db.query<{ pages: Page[]; other: Credit[] }>(
      eligibleTouches +
        `, unique_sources as (
 select customer_id,source,amount,bool_or(first_rank=1) initial,bool_or(last_rank=1) final,
 count(*) over(partition by customer_id) parts from eligible group by customer_id,source,amount
 ), credits as (
 select source,count(*) filter(where initial) firsts,count(*) filter(where final) buyers,
 count(*) filter(where not final) assists,coalesce(sum(amount) filter(where final),0) sale,sum(amount/parts) shared
 from unique_sources group by source
 ), pages as (
 select h.*,h.id source,coalesce(a.requests,0) requests,coalesce(firsts,0) firsts,coalesce(buyers,0) buyers,
 coalesce(assists,0) assists,coalesce(sale,0) sale,coalesce(shared,0) shared from public.hub_pages h
 left join (select page,count(distinct customer_id) requests from touches where page is not null group by page) a on a.page=h.id
 left join credits on source=h.id::text
 ), other as (
 select coalesce(m.name,c.source) label,c.* from credits c left join public.campaigns m on 'campaign:'||m.id=c.source
 where not exists(select from public.hub_pages h where h.id::text=c.source)
 )
 select coalesce((select jsonb_agg(p order by created_at desc) from pages p),'[]') pages,
 coalesce((select jsonb_agg(o order by buyers desc) from other o),'[]') other`,
    )
  ).rows;
  // Intention to treat: keep unsent assignments. Exclude prior buyers before comparing arms.
  const trials = (
    await db.query<Trial>(
      sales +
        `,
 cohort as (
 select m.id,m.name,m.starts_at,m.starts_at+make_interval(days=>m.attribution_window_days) stop,
 ((app.campaign_bucket(m.id,a.customer_id)<m.control_group_pct)=(a.group_name='control')) assigned_correctly,a.group_name='treatment' treated,a.assigned_at,s.purchased_at,
 exists(select from public.campaign_logs l where l.campaign_id=m.id and l.customer_id=a.customer_id
 and l.status not in ('failed','suppressed','queued') and l.sent_at>=m.starts_at and l.sent_at<m.starts_at+make_interval(days=>m.attribution_window_days)) sent
 from public.campaigns m join public.campaign_assignments a on a.campaign_id=m.id
 join public.customers c on c.id=a.customer_id and c.erased_at is null
 left join sale s on s.customer_id=a.customer_id
 where m.status in ('running','completed','measured') and m.starts_at<=now() and a.group_name in ('treatment','control')
 and (s.purchased_at is null or s.purchased_at>=m.starts_at))
 select name,stop<=now() mature,bool_and(assigned_correctly and assigned_at<=starts_at and (treated or not sent)) and bool_or(treated and sent) as clean,
 count(*) filter(where treated)::int nt,count(*) filter(where not treated)::int nc,
 count(*) filter(where treated and purchased_at<stop)::int bt,count(*) filter(where not treated and purchased_at<stop)::int bc
 from cohort group by id,name,starts_at,stop order by starts_at desc limit 20`,
    )
  ).rows;
  return { ...report, trials: trials.map((x) => ({ ...x, effect: lift(x) })) };
}
