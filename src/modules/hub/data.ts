import type { PoolClient } from 'pg';
import { match, priorities, type Landing } from './guide.ts';
export async function available(db: PoolClient) {
  return !!(await db.query("SELECT to_regclass('public.hub_rules') IS NOT NULL ok")).rows[0].ok;
}
const queue = `with open as (
select distinct on(q.customer_id) q.id,q.customer_id,q.product_id,q.product_text,q.outcome,q.asked,q.created_at,c.code,
coalesce(h.stage,'needs') stage,coalesce(h.due,(q.created_at at time zone app.business_tz())::date) due,
c.consent_sms and not c.archived_for_marketing consent,
count(*) over(partition by q.customer_id) interest
from public.inquiries q join public.customers c on c.id=q.customer_id left join public.hub_contacts h on h.inquiry_id=q.id
where q.status='open' and q.outcome<>'bought' and c.erased_at is null and not exists
(select from public.v_valid_invoices v where v.customer_id=c.id and v.status='completed')
order by q.customer_id,q.created_at desc,q.id),
ranked as (select o.*,coalesce(p.name,o.product_text,'درخواست راهنمایی') product,
coalesce((select sum(quantity) from public.inventory_events where product_id=p.id),0)>0 stock,
case stage when 'ready' then 40 when 'compare' then 25 when 'needs' then 15 else 5 end +
case when interest>1 then 15 else 0 end + case when due<$1::date then 20 else 0 end +
case when outcome='too_expensive' then 5 else 0 end score
from open o left join public.products p on p.id=o.product_id and p.is_active)`;
export async function summary(db: PoolClient, day: string, remaining: number | null) {
  const r = (
    await db.query(
      queue +
        ` select
 count(*) filter(where due<=$1::date and stage<>'lost')::int due,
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
export async function details(db: PoolClient, day: string, remaining: number | null) {
  const hint = await summary(db, day, remaining);
  const leads = (
    await db.query(
      queue +
        ` select *,due::text as next_day from ranked order by (stage='lost'),(due<=$1::date) desc,score desc,due,id`,
      [day],
    )
  ).rows;
  const pages = (
    await db.query<
      Landing & { active: boolean; requests: number; buyers: number; sale: number }
    >(`with first_contact as (
select distinct on (q.customer_id) q.customer_id,r.hub_page,q.created_at
from public.storefront_requests r join public.inquiries q on q.id=r.inquiry_id join public.customers c on c.id=q.customer_id and c.erased_at is null
order by q.customer_id,q.created_at,q.id),
first_sale as (select distinct on(customer_id) customer_id,id,purchased_at,subtotal-discount_amount sale from public.v_valid_invoices
where status='completed' and purchased_at<=now() and customer_id is not null order by customer_id,purchased_at,id)
select h.*,count(f.customer_id)::int requests,count(b.id) filter(where b.purchased_at>=f.created_at)::int buyers,
coalesce(sum(b.sale) filter(where b.purchased_at>=f.created_at),0)::float8 sale
from public.hub_pages h left join first_contact f on f.hub_page=h.id left join first_sale b on b.customer_id=f.customer_id
group by h.id order by h.created_at desc`)
  ).rows;
  const {
    rows: [store],
  } =
    await db.query(`select s.name,s.id,f.enabled,f.code,r.coach,r.last_run::text,ms.messaging_enabled,pg.referee_reward::float8 gift,pg.referrer_reward::float8 reward,pg.referrer_reward_type kind,pg.enabled referral,pg.hold_days,pg.min_order_amount::float8 minimum,
app.gift_gate(s.id,coalesce(pg.referee_reward+pg.referrer_reward,150000)) gate
from public.sellers s left join public.storefront_settings f on f.seller_id=s.id left join public.hub_rules r on r.seller_id=s.id left join public.messaging_settings ms on ms.seller_id=s.id left join public.referral_programs pg on pg.seller_id=s.id where s.id=app.current_seller_id()`);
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
  const directory = (
    await db.query<{
      seller_id: string;
      city: string;
      trade: string;
      label: string;
      wanted: string;
      visible: boolean;
    }>('select * from public.hub_directory')
  ).rows;
  const mine = directory.find((x) => x.seller_id === store.id);
  const others = mine?.visible
    ? directory.filter((x) => x.seller_id !== store.id).sort((a, b) => match(mine, b) - match(mine, a))
    : [];
  const deals = (
    await db.query(`select d.*,d.partner=app.current_seller_id() incoming,dir.label,g.active live from public.hub_deals d
left join public.hub_directory dir on dir.seller_id=case when d.partner=app.current_seller_id() then d.seller_id else d.partner end
left join public.gift_links g on g.id=d.link where state<>'closed' order by d.created_at desc`)
  ).rows;
  return { store, leads, hint, pages, categories, invited, mine, others, deals };
}
