import type { PoolClient } from 'pg';
import type { Facts, Spec } from '../../lib/acquisition-plan';
import type { Channel } from './index';
export type Plan = {
  id: string;
  spec: Spec;
  ends: string;
  first: string;
  revision: number;
  manual: number | null;
  linked: number;
  missing: number;
  spent: number | null;
  reach: number | null;
  days: number;
  windowDays: number;
  ready: boolean;
};
export type Archive = {
  first: string;
  decision: string;
  spec: Spec;
  review: { buyers: number; sales: number; net: number | null; comment: string; result: string };
};
export type Prospect = {
  inquiry: string;
  id: string;
  code: string;
  product: string;
  arm: 'a' | 'b';
  asked: string;
};
export type Mix = { channel: Channel | 'unknown'; buyers: number; sales: number; repeat: number };
export async function installed(db: PoolClient) {
  return (
    await db.query(
      "SELECT to_regclass('public.acquisition_plans') IS NOT NULL AND to_regclass('public.acquisition_replies') IS NOT NULL AS ready",
    )
  ).rows[0].ready as boolean;
}
export async function currentPlan(db: PoolClient, day: string, lock = false, selected: string | null = null) {
  return (
    (
      await db.query<Plan>(
        `select id,spec,ends::text,(started at time zone app.business_tz())::date::text as first, revision,
 spent::float8 manual, x.linked,x.missing,
 case when spent is not null and x.missing=0 then (spent+x.linked)::float8 end spent,reach::float8,greatest(0,ends-$1::date+1) days,$1::date>ends+(measure_days) ready, measure_days "windowDays"
 from public.acquisition_plans p cross join lateral (select coalesce(sum(h.spend+h.creative_cost+h.credit_cost),0)::float8 linked,count(*) filter(where spend is null)::int missing from public.hub_pages h where h.cost_plan=p.id) x where closed is null and (($2::uuid is null and not tracking and ends>=$1::date) or id=$2::uuid) limit 1 ${lock ? 'for update of p' : ''}`,
        [day, selected],
      )
    ).rows[0] ?? null
  );
}
export async function archive(db: PoolClient) {
  return (
    await db.query<Archive>(
      `select (started at time zone app.business_tz())::date::text as first,spec,decision,review from public.acquisition_plans where closed is not null order by closed desc limit 10`,
    )
  ).rows;
}
// The first qualifying inquiry owns a first invoice across overlapping measurement periods.
export async function trackingPlans(db: PoolClient, day: string) {
  return (
    await db.query<{ id: string; first: string; ends: string; ready: boolean; channel: Channel }>(
      `select id,(started at time zone app.business_tz())::date::text as first,ends::text,ends+measure_days<$1::date ready,spec->>'channel' channel from public.acquisition_plans where closed is null and ends<$1::date order by ends desc,id`,
      [day],
    )
  ).rows;
}
export async function progress(db: PoolClient, id: string) {
  const sql = `WITH p AS (select id,started,spec,make_interval(days=>(measure_days)) lag_time,app.day_start(ends+1) z from public.acquisition_plans where id=$1 and closed is null),
 asks AS MATERIALIZED (select i.* from public.inquiries i,p where i.created_at>=p.started and i.created_at<p.z and i.created_at<=now()),
 leads as (select distinct on(i.customer_id) i.id ask_id,i.customer_id,i.product_id,i.product_text,i.created_at,i.outcome,i.status,i.asked,
 c.code,case when get_byte(decode(md5(p.id::text||i.customer_id::text),'hex'),0)<128 then 'a' else 'b' end arm
 from asks i join public.customers c on c.id=i.customer_id cross join p
 where c.erased_at is null order by i.customer_id,i.created_at,i.id),
 recent as materialized (
 select i.id,i.customer_id,i.purchased_at,i.subtotal-i.discount_amount sale,i.net_profit,
 row_number() over(partition by i.customer_id order by i.purchased_at,i.id) rn
 from public.v_valid_invoices i,p where i.status='completed' and i.customer_id is not null
 and i.purchased_at>=p.started and i.purchased_at<=now() and i.purchased_at<p.z+(select lag_time from p)),
 candidates as (select customer_id from recent union select customer_id from leads),
 fresh as (select c.customer_id from candidates c,p where not exists(
 select from public.v_valid_invoices v where v.customer_id=c.customer_id and v.status='completed' and v.purchased_at<p.started)),
 buyers as materialized (
 select r.*,case when exists(select from public.invoice_items it where it.invoice_id=r.id)
 and not exists(select from public.invoice_items it where it.invoice_id=r.id and coalesce(it.cost_price,0)<=0) then net_profit end gain,
 coalesce(c.acquisition_channel,case when c.referred_by_customer_id is not null then 'referral' end,'unknown') channel
 from recent r join fresh using(customer_id) join public.customers c on c.id=r.customer_id where rn=1 and c.erased_at is null),
 ownership as materialized (
 select b.*,o.owner_id,o.direct from buyers b
 left join lateral (
 select a.id owner_id,exists(select from public.hub_visits v join public.hub_pages h on h.id=v.page
 where v.inquiry_id=q.ask_id and h.cost_plan=a.id) direct
 from public.acquisition_plans a cross join lateral (
 select i.id ask_id,i.created_at from public.inquiries i where i.customer_id=b.customer_id
 and i.created_at>=a.started and i.created_at<app.day_start(a.ends+1) and i.created_at<=b.purchased_at
 order by i.created_at,i.id limit 1) q
 where a.started<=b.purchased_at and a.ends>=(b.purchased_at at time zone app.business_tz())::date-180
 and b.purchased_at<q.created_at+make_interval(days=>a.measure_days)
 and (a.closed is null or b.purchased_at<=a.closed)
 order by q.created_at,a.id limit 1) o on true),
 goal as (select b.*,b.purchased_at>=p.z late,(b.direct or b.channel=p.spec->>'channel') verified
 from ownership b,p where b.owner_id=p.id),
 trial as materialized (
 select l.*,b.purchased_at,b.gain,(b.owner_id=p.id and b.purchased_at<l.created_at+(select lag_time from p)) won,
 (r.customer_id is not null and r.created_at<l.created_at+(select lag_time from p)) answered,
 f.id inquiry,q.product_id current_product,q.product_text current_text,q.asked current_asked,f.due,
 (f.stage<>'lost' and f.due<=(now() at time zone app.business_tz())::date and b.id is null and (now()<f.created_at+(select lag_time from p) or f.scheduled is not null) and now()<p.z+(select lag_time from p)) pipeline,
 (f.pending and f.due<=(now() at time zone app.business_tz())::date and b.id is null and (now()<f.created_at+(select lag_time from p) or f.scheduled is not null) and now()<p.z+(select lag_time from p)) pending
 from leads l join fresh using(customer_id) cross join p left join ownership b on b.customer_id=l.customer_id
 left join public.v_acquisition_followup f on f.customer_id=l.customer_id and f.created_at<p.z
 left join public.inquiries q on q.id=f.id
 left join public.acquisition_replies r on r.customer_id=l.customer_id and r.plan_id=p.id
 where b.id is null or b.purchased_at>=l.created_at),
 arms as (select arm,count(*) people,count(*) filter(where won) buyers,count(*) filter(where answered) answered,
 case when count(*) filter(where won and gain is null)=0 then coalesce(sum(gain) filter(where won),0) end gain from trial group by arm),
 mix as (select channel,count(*) buyers,sum(g.sale) sales,count(r.id) as repeat from goal g cross join p left join recent r on r.customer_id=g.customer_id and r.rn=2 and r.purchased_at<p.z group by channel)
 select jsonb_build_object('storeBuyers',(select count(*) from buyers b,p where b.purchased_at<p.z),
 'storeSales',(select coalesce(sum(sale),0) from buyers b,p where b.purchased_at<p.z),
 'late',count(*) filter(where late),'matched',count(*) filter(where verified),
 'matchedGain',case when count(*) filter(where verified and gain is null)=0 then coalesce(sum(gain) filter(where verified),0) end,
 'buyers',count(*),'sales',coalesce(sum(sale),0),'gain',case when count(*)=count(gain) then coalesce(sum(gain),0) end,
 'costMissing',count(*)-count(gain),'second',coalesce((select sum(repeat) from mix),0),
 'anonymous',(select count(*) from asks where customer_id is null and channel<>'in_store'),
 'mature',(select count(*) from trial where created_at<=now()-(select lag_time from p)),
 'matureBuyers',(select count(*) from trial where won and created_at<=now()-(select lag_time from p)),
 'pipeline',(select count(*) from trial where pipeline),
 'people',(select count(*) from trial),'converted',(select count(*) from trial where won),
 'price',(select count(*) from trial where outcome='too_expensive'),'stock',(select count(*) from trial where outcome='out_of_stock'),
 'waiting',(select count(*) from trial where pending),
 'a',(select to_jsonb(a) from arms a where arm='a'),'b',(select to_jsonb(a) from arms a where arm='b')) facts,
 coalesce((select jsonb_agg(x) from (select t.customer_id id,t.code,t.inquiry,t.arm,t.current_asked asked,coalesce(pr.name,t.current_text) product
 from trial t left join public.products pr on pr.id=t.current_product where pending order by t.due,t.created_at,t.customer_id limit 20)x),'[]') queue,
 coalesce((select jsonb_agg(m order by buyers desc) from mix m),'[]') mix from goal`;
  const row = (await db.query<{ facts: Facts; queue: Prospect[]; mix: Mix[] }>(sql, [id])).rows[0];
  for (const arm of ['a', 'b'] as const) row.facts[arm] ??= { people: 0, buyers: 0, answered: 0, gain: 0 };
  return row;
}
export type Audience = {
  channel: Channel | 'unknown';
  category: string;
  people: number;
  avg: number;
  profit: number | null;
  repeat: number;
};
export type Demand = { product: string; people: number; lost: number; price: number; stock: number };
export async function discovery(db: PoolClient, day: string) {
  // 90 completed days. First invoice only. A basket is classified by its largest line.
  const {
    rows: [result],
  } = await db.query<{
    cities: { city: string; people: number; buyers: number }[];
    audience: Audience[];
    demand: Demand[];
    ticket: number | null;
    unit: number | null;
    buyers: number;
  }>(
    `
 with ranked as (
 select i.id,i.customer_id,i.purchased_at,i.subtotal-i.discount_amount sale,i.net_profit,
 lead(i.id) over(partition by i.customer_id order by i.purchased_at,i.id) next_id,
 row_number() over(partition by i.customer_id order by i.purchased_at,i.id) rn
 from public.v_valid_invoices i where status='completed' and customer_id is not null and purchased_at<app.day_start($1::date)),
 firsts as materialized(
 select coalesce(c.acquisition_channel,case when c.referred_by_customer_id is not null then 'referral' end,'unknown') channel,
 coalesce(it.category,'بدون دسته') category, r.sale,case when it.known then r.net_profit end gain,(r.next_id is not null)::int again
 from ranked r join public.customers c on c.id=r.customer_id
 left join lateral(select pc.name category,bool_and(t.cost_price>0) over() known from public.invoice_items t
 left join public.products pr on pr.id=t.product_id left join public.product_categories pc on pc.id=pr.category_id
 where t.invoice_id=r.id order by t.quantity*t.unit_price desc,t.id limit 1) it on true
 where r.rn=1 and r.purchased_at>=app.day_start($1::date-90) and c.erased_at is null),
 cohorts as (select channel,category,count(*) people,round(avg(sale)) avg,case when count(*)=count(gain) then round(avg(gain)) end profit,
 sum(again) as repeat from firsts group by 1,2 having count(*)>=5 order by profit desc nulls last,people desc,category limit 5),
 local_interest as (
 select c.id,btrim(c.city) city,min(i.created_at) asked from public.inquiries i join public.customers c on c.id=i.customer_id
 where i.created_at>=app.day_start($1::date-90-$2::int) and i.created_at<app.day_start($1::date-$2::int)
 and nullif(btrim(c.city),'') is not null and c.erased_at is null group by c.id,c.city),
 cities as (
 select l.city,count(*) people,count(*) filter(where first.first_time<l.asked+make_interval(days=>$2::int)) buyers from local_interest l
 left join lateral(select min(v.purchased_at) first_time from public.v_valid_invoices v where v.customer_id=l.id and v.status='completed' and v.purchased_at<app.day_start($1::date)) first on true
 where first.first_time is null or first.first_time>l.asked group by l.city having count(*)>=5 order by count(*)-count(*) filter(where first.first_time<l.asked+make_interval(days=>$2::int)) desc limit 4),
 requests as (select coalesce(p.name,i.product_text) product,count(*) people,count(*) filter(where status<>'converted' and outcome<>'bought') lost,
 count(*) filter(where outcome='too_expensive') price,count(*) filter(where outcome='out_of_stock') stock
 from public.inquiries i left join public.products p on p.id=i.product_id
 where i.created_at>=app.day_start($1::date-90) and i.created_at<app.day_start($1::date)
 group by 1 having count(*) filter(where status<>'converted' and outcome<>'bought')>=3 order by lost desc,people desc limit 5)
 select count(*)::int buyers,round(avg(sale))::float8 ticket,case when count(*)=count(gain) then round(avg(gain))::float8 end unit,
 coalesce((select jsonb_agg(x) from cities x),'[]') cities,coalesce((select jsonb_agg(x) from cohorts x),'[]') audience,coalesce((select jsonb_agg(x) from requests x),'[]') demand from firsts`,
    [day, (await db.query('select app.purchase_window($1::date) w', [day])).rows[0].w],
  );
  return result;
}
