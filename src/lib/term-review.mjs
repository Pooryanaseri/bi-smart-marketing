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
 sales.*,reviews.* from windows cross join lateral (
 select count(*) orders,coalesce(sum(subtotal-discount_amount),0) revenue,sum(net_profit) profit
 from public.v_valid_invoices where seller_id=app.current_seller_id() and status='completed' and purchased_at>=a and purchased_at<z
 ) sales cross join lateral (
 select count(*) programs,count(*) filter(where state='done') finished,count(*) filter(where state in ('pending','info','consent','ready')) waiting,
 sum(case when state='done' and body#>>'{result,cost}' ~ '^[0-9]{1,12}$' then (body#>>'{result,cost}')::numeric end) costs,
 jsonb_agg(jsonb_build_object('issue',body->>'issue','state',state,'action',body->>'action','person',body->>'person','result',body#>>'{result,note}') order by modified desc) items
 from public.coach_reviews where seller_id=app.current_seller_id() and kind='plan' and modified>=a and modified<z
 ) reviews order by a desc`);
  return rows;
}
