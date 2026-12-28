import type { PoolClient } from 'pg';
import { rank, type Lead } from './rank.ts';
import { experiments } from './experiment.ts';
import { attribution } from './attribution.ts';
import { partners } from './partners.ts';
import { priorities } from './guide.ts';
export async function available(db: PoolClient) {
  return !!(await db.query("SELECT to_regclass('public.hub_rules') IS NOT NULL ok")).rows[0].ok;
}
const queue = `with open as (
select h.barrier,h.budget::float8 budget,h.deal::float8 deal,h.decision_on::text decision,h.proposal,h.occasion_kind occasion,q.id,q.customer_id,q.product_id,q.product_text,q.outcome,q.asked,q.created_at,c.code,q.channel||'/'||q.asked segment,
 extract(epoch from now()-q.created_at)/86400 age,extract(hour from q.created_at at time zone app.business_tz())::int contact_hour,
f.stage,f.due,f.pending,f.interest,c.consent_sms and not c.archived_for_marketing consent
from public.v_acquisition_followup f join public.inquiries q on q.id=f.id join public.customers c on c.id=q.customer_id left join public.hub_contacts h on h.inquiry_id=q.id
where c.erased_at is null and not exists
(select from public.v_valid_invoices v where v.customer_id=c.id and v.status='completed' and v.purchased_at<=now())),
ranked as (select o.*,coalesce(p.name,o.product_text,'درخواست راهنمایی') product,
case when p.id is not null then coalesce((select sum(quantity) from public.inventory_events where product_id=p.id),0)>0 end stock,
case stage when 'ready' then 40 when 'compare' then 25 when 'needs' then 15 else 5 end +
case when interest>1 then 15 else 0 end + case when due<$1::date then 20 else 0 end +
case when outcome='too_expensive' then 5 else 0 end score
from open o left join public.products p on p.id=o.product_id and p.is_active)`;
export async function summary(db: PoolClient, day: string, remaining: number | null) {
  const r = (
    await db.query(
      queue +
        ` select
 count(*) filter(where due<=$1::date and pending)::int due,
 count(*) filter(where stage='lost')::int lost,
 (select count(*)::int from public.hub_pages where active and exists(select from public.storefront_settings where enabled)) pages,
 (select count(*)::int from public.hub_deals where state='active') links,
 (select count(*)::int from public.hub_deals where state='pending' and partner=app.current_seller_id()) waiting,
 coalesce((select quota from public.hub_rules),0) quota from ranked`,
      [day],
    )
  ).rows[0];
  return { ...r, action: priorities(remaining, r.due, r.pages, r.links, r.quota, r.waiting) };
}
export async function details(db: PoolClient, day: string, remaining: number | null, longCycle = false) {
  const hint = await summary(db, day, remaining);
  const raw = (
    await db.query<Lead>(
      queue +
        ` select *,due::text as next_day,
 (select b.name||' · '||b.sale_price::text||' تومان' from public.products a join public.products b on b.category_id=a.category_id and b.sale_price<a.sale_price and (ranked.budget is null or b.sale_price<=ranked.budget)
 where a.id=ranked.product_id and b.is_active and b.sale_price>b.decision_cost and b.decision_cost>0 and (select sum(quantity) from public.inventory_events e where e.product_id=b.id)>0
 order by b.sale_price desc,b.id limit 1) alternative from ranked order by pending desc,(stage='lost'),(due<=$1::date) desc,score desc,due,id`,
      [day],
    )
  ).rows;
  const { pages, other, trials } = await attribution(db);
  const {
    rows: [store],
  } =
    await db.query(`select s.name,s.id,f.enabled,f.code,coalesce(r.contact_cost,0) contact_cost,r.allow_single,pg.min_referrer_orders,r.last_run::text,ms.messaging_enabled,pg.referee_reward::float8 gift,pg.referrer_reward::float8 reward,pg.referrer_reward_type kind,pg.enabled referral,pg.hold_days,pg.min_order_amount::float8 minimum,
app.gift_gate(s.id,coalesce(pg.referee_reward+pg.referrer_reward,150000)) gate
from public.sellers s left join public.storefront_settings f on f.seller_id=s.id left join public.hub_rules r on r.seller_id=s.id left join public.messaging_settings ms on ms.seller_id=s.id left join public.referral_programs pg on pg.seller_id=s.id where s.id=app.current_seller_id()`);
  const { leads, validation } = await rank(db, raw, day, store.contact_cost, longCycle);
  const tests = await experiments(db);
  const categories = (
    await db.query(
      'select distinct pc.name from public.products p join public.product_categories pc on pc.id=p.category_id where p.is_active and p.sale_price>0 order by pc.name',
    )
  ).rows;
  const invited = (
    await db.query(`select c.code,c.id,g.code as gift_code,x.status,count(r.id)::int referrals,count(r.id) filter(where r.status='rewarded')::int rewarded
from public.smart_suggestions x join public.customers c on c.id=x.customer_id and c.erased_at is null
left join public.gift_links g on g.customer_id=c.id and g.kind='friend' and g.active and g.eligible_checked_at>now()-interval '60 days'
left join public.referral_logs r on r.referrer_id=c.id where x.suggestion_type='referral_invite'
group by c.id,g.code,x.id order by x.created_at desc limit 25`)
  ).rows;
  const { mine, others } = await partners(db, store.id);
  const deals = (
    await db.query(`select d.*,d.partner=app.current_seller_id() incoming,dir.label,g.active live,
 m.people,m.buyers,m.net_profit,m.commission,m.paid,
 case when d.state='pending' and d.partner=app.current_seller_id() then
 (app.gift_gate(d.partner,ceil(d.amount*100::numeric/(100-d.pct)))->>'avg_profit')::float8 end basis
 from public.hub_deals d
 left join jsonb_to_recordset(public.partner_report()) as m(id uuid,people int,buyers int,net_profit float8,commission float8,paid float8)
 on m.id=d.link and d.partner=app.current_seller_id()
left join public.hub_directory dir on dir.seller_id=case when d.partner=app.current_seller_id() then d.seller_id else d.partner end
left join public.gift_links g on g.id=d.link where state<>'closed' or d.link is not null order by d.created_at desc`)
  ).rows;
  return {
    store,
    validation,
    tests,
    leads,
    hint,
    pages,
    other,
    trials,
    categories,
    invited,
    mine,
    others,
    deals,
  };
}

export async function dueLeads(db:PoolClient,day:string){
 if(!await available(db))return []
 return (await db.query<{id:string;customer_id:string;code:string;product:string;due:string}>(queue+
 " select id,customer_id,code,product,due::text from ranked where pending and stage<>'lost' and due<=$1::date order by due,id",[day])).rows
}
