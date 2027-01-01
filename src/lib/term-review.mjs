// Use the actual subscription boundaries, independent of the financial goal horizon.
export async function termReview(db) {
  const { rows } = await db.query(`with periods as (
 select lower(r) a,upper(r) b from public.subscriptions s cross join lateral unnest(s.term_periods) r
 where s.seller_id=app.current_seller_id() and lower(r)<=now()
 union all
 select created_at,trial_ends_at
 from public.subscriptions where seller_id=app.current_seller_id() and trial_ends_at>created_at
 union all
 select greatest(trial_ends_at,created_at),paid_until from public.subscriptions where seller_id=app.current_seller_id() and cardinality(term_periods)=0 and paid_until is not null
 ), windows as (select a,b,least(b,statement_timestamp()) z from periods where a<b order by a desc limit 12)
 select a,b, b<=now() ended,
 (select count(*) from public.store_interviews where seller_id=app.current_seller_id() and started>=a and started<z) meetings,
 (select count(*) from public.inquiries where seller_id=app.current_seller_id() and created_at>=a and created_at<z) requests,
 (select count(*) from public.support_task_log where seller_id=app.current_seller_id() and done_at>=a and done_at<z) tasks,
 (select coalesce(sum(minutes),0) from public.support_task_log where seller_id=app.current_seller_id() and done_at>=a and done_at<z) minutes,
 matches.*,
 (select count(minutes) from public.support_task_log where seller_id=app.current_seller_id() and done_at>=a and done_at<z) timed,
 (select count(*) from public.call_logs where seller_id=app.current_seller_id() and called_at>=a and called_at<z) contacts,
 (select jsonb_agg(jsonb_build_object('month',m,'sales',coalesce((select sum(subtotal-discount_amount) from public.v_valid_invoices
   where seller_id=app.current_seller_id() and status='completed' and purchased_at>=m and purchased_at<least(z,m+interval '1 month')),0)) order by m)
  from generate_series(a,z-interval '1 microsecond',interval '1 month') m) trend,
 sales.*,effects.*,reviews.* from windows cross join lateral (
 select count(customer_id) identified,count(*) orders,coalesce(sum(subtotal-discount_amount),0) revenue,sum(net_profit) profit
 from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at>=a and purchased_at<z
 ) sales cross join lateral (
 select count(*) mature,count(i.customer_id) trackable,count(*) filter(where x.conv) converted,
 count(*) filter(where x.conv and x.exact_item) same_item
 from app.inquiry_matches(a,z) x join public.inquiries i on i.id=x.request_id and i.seller_id=app.current_seller_id() where x.mature
 ) matches cross join lateral (
 select count(realized_delta) measured,sum(realized_delta) delta
 from public.expectation_vs_realized((z at time zone 'Asia/Tehran')::date + 1)
 where starts_at>=a and starts_at<z
 ) effects cross join lateral (
 select count(*) programs,count(*) filter(where state='done') finished,count(*) filter(where state in ('pending','info','consent','ready')) waiting,
 sum(case when state='done' and body#>>'{result,cost}' ~ '^[0-9]{1,12}$' then (body#>>'{result,cost}')::numeric end) costs,
 jsonb_agg(jsonb_build_object('source',body#>>'{finding,source}','issue',body->>'issue','state',state,'action',body->>'action','person',body->>'person','end',body->>'end','result',body#>>'{result,note}') order by modified desc) items
 from (
   select event->>'state' state,(event->>'at')::timestamptz modified,
     case when event->>'version'=c.version::text then c.body
          else coalesce(nullif(event->'snapshot','null'::jsonb),'{}'::jsonb)||jsonb_build_object('action',event->>'action') end body
   from public.coach_reviews c cross join lateral (
     select h event from jsonb_array_elements(c.history) h
     where (h->>'at')::timestamptz<z order by (h->>'at')::timestamptz desc,(h->>'version')::int desc limit 1
   ) last_event
   where c.seller_id=app.current_seller_id() and c.kind='plan'
    and ((event->>'at')::timestamptz>=a or event->>'state' in ('pending','info','consent','ready'))
 ) as period_plans
 ) reviews order by a desc`);
  return rows;
}
