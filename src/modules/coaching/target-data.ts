import type { PoolClient } from 'pg';
import type { Activity, Channel } from '../../lib/growth-target';

// Use complete local days for normal pace and the open business day for the
// actual balance. The lookback can cross the start of a new goal.
export async function activity(db: PoolClient, day: string) {
  return (
    await db.query<Activity>(
      `
 WITH days AS (
 SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date-$1::date d,
 i.subtotal-i.discount_amount goods,i.net_profit profit,
 EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id)
 AND NOT EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id AND coalesce(it.cost_price,0)<=0) AS costed
 FROM public.v_valid_invoices i WHERE i.status='completed'
 AND i.purchased_at>=app.day_start($1::date-14) AND i.purchased_at<app.day_start($1::date+1))
 SELECT (app.recording_check($1::date,$1::date)->>'complete')::boolean recorded,coalesce(sum(goods) FILTER(WHERE d BETWEEN -7 AND -1),0)::float8 recent,
 coalesce(sum(goods) FILTER(WHERE d<-7),0)::float8 prior,
 coalesce(sum(profit) FILTER(WHERE d BETWEEN -7 AND -1),0)::float8 "recentProfit",
 coalesce(sum(profit) FILTER(WHERE d<-7),0)::float8 "priorProfit",
 count(*) FILTER(WHERE d BETWEEN -7 AND -1)::int orders,
 coalesce(sum(goods) FILTER(WHERE d=0),0)::float8 today,
 coalesce(sum(profit) FILTER(WHERE d=0),0)::float8 "todayProfit",
 count(distinct d) FILTER(WHERE d<0)::int "activeDays",
 coalesce(bool_and(costed),false) "costsKnown" FROM days
 `,
      [day],
    )
  ).rows[0];
}

const linked = ` calls AS MATERIALIZED(
 SELECT l.seller_id,l.customer_id,l.called_at,l.outcome FROM public.call_logs l, span s WHERE l.called_at>=s.first AND l.called_at<s.finish),
 extras AS MATERIALIZED(
 SELECT a.seller_id,a.invoice_id,a.product_id,a.accepted,a.created_at FROM public.till_addons a,span s WHERE a.created_at>=s.first AND a.created_at<s.finish),
 invoices AS MATERIALIZED(
 SELECT i.id,i.customer_id,i.seller_id,i.purchased_at,i.subtotal-i.discount_amount goods,i.net_profit
 FROM public.v_valid_invoices i,span s WHERE i.status='completed' AND i.purchased_at>=s.first AND i.purchased_at<s.today
 AND EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id)
 AND NOT EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id AND coalesce(it.cost_price,0)<=0)
 AND NOT EXISTS(SELECT FROM public.campaign_logs l JOIN public.campaigns c ON c.seller_id=l.seller_id AND c.id=l.campaign_id
 WHERE l.seller_id=i.seller_id AND l.customer_id=i.customer_id AND l.sent_at<=i.purchased_at AND i.purchased_at<l.sent_at+make_interval(days=>c.attribution_window_days)
 AND l.status NOT IN ('failed','queued','suppressed'))),
 matched AS MATERIALIZED(
 SELECT DISTINCT ON (l.seller_id,l.customer_id,(l.called_at AT TIME ZONE app.business_tz())::date)
 i.id,i.seller_id,i.goods,i.net_profit FROM calls l JOIN invoices i ON i.seller_id=l.seller_id AND i.customer_id=l.customer_id
 AND i.purchased_at>=l.called_at AND i.purchased_at<app.day_start((l.called_at AT TIME ZONE app.business_tz())::date+1)
 WHERE l.outcome NOT IN ('no_answer','wrong_number')
 ORDER BY l.seller_id,l.customer_id,(l.called_at AT TIME ZONE app.business_tz())::date,i.purchased_at,i.id),
 sold AS (
 SELECT i.id,it.product_id,least(i.goods,sum(it.quantity*it.unit_price-it.discount_amount)) goods,sum(it.net_profit) net_profit
 FROM invoices i JOIN public.invoice_items it ON it.seller_id=i.seller_id AND it.invoice_id=i.id
 WHERE EXISTS(SELECT FROM extras a,span s WHERE a.seller_id=i.seller_id AND a.invoice_id=i.id AND a.product_id=it.product_id AND a.accepted AND a.created_at<s.today)
 AND NOT EXISTS(SELECT FROM matched m WHERE m.seller_id=i.seller_id AND m.id=i.id)
 GROUP BY i.id,i.goods,it.product_id),
`;
// Same-day associations only. Each completed invoice can be attached to a
// single successful personal touch OR its accepted add-ons. Ignore overlapping
// marketing, missing costs, returns and anonymous contact matches.
export async function channels(db: PoolClient, day: string) {
  return (
    await db.query<Channel>(
      `
 WITH span AS (SELECT app.day_start($1::date-56) first,app.day_start($1::date-7) recent,
 app.day_start($1::date) today,app.day_start($1::date+1) finish),
${linked}
 pairs AS (
 SELECT r.antecedent_id,r.product_id FROM public.till_addon_rules() r
 WHERE r.unit_profit>0 AND r.price>r.unit_profit AND (SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.product_id=r.product_id)>0),
 on_hand AS (SELECT coalesce(sum(stock),0) n FROM (SELECT e.product_id,greatest(0,floor(sum(e.quantity))) stock
 FROM public.inventory_events e WHERE e.product_id IN (SELECT product_id FROM pairs) GROUP BY e.product_id) items),
 opportunities AS (
 SELECT count(distinct i.id)::int n FROM invoices i,span s WHERE i.purchased_at>=s.recent
 AND EXISTS(SELECT FROM public.invoice_items it JOIN pairs p ON p.antecedent_id=it.product_id WHERE it.seller_id=i.seller_id AND it.invoice_id=i.id))
 SELECT 'contacts' AS key,
 (SELECT count(*)::int FROM calls WHERE called_at<s.today) attempts,
 (SELECT count(*)::int FROM matched) wins,
 (SELECT coalesce(sum(goods),0)::float8 FROM matched) goods,
 (SELECT coalesce(sum(net_profit),0)::float8 FROM matched) profit,
 (SELECT count(*)::int FROM calls WHERE called_at>=s.today) today,
 (SELECT ceil(count(*)/7.0)::int FROM calls WHERE called_at>=s.recent AND called_at<s.today) routine,
 0 available FROM span s
 UNION ALL SELECT 'addons',
 (SELECT count(*)::int FROM extras WHERE created_at<s.today),
 (SELECT count(*)::int FROM sold),
 (SELECT coalesce(sum(goods),0)::float8 FROM sold),
 (SELECT coalesce(sum(net_profit),0)::float8 FROM sold),
 (SELECT count(*)::int FROM extras WHERE created_at>=s.today),
 (SELECT ceil(count(*)/7.0)::int FROM extras WHERE created_at>=s.recent AND created_at<s.today),
 least((SELECT n FROM on_hand),greatest(0,(SELECT ceil(n/7.0)::int FROM opportunities)-(SELECT count(*)::int FROM extras WHERE created_at>=s.today)))::int
 FROM span s
 `,
      [day],
    )
  ).rows;
}

export type Linked = { key: 'contacts' | 'addons'; n: number; wins: number; sales: number; profit: number };
export async function linkedOrders(db: PoolClient, since: string, end: string) {
  return (
    await db.query<Linked>(
      `WITH span AS (SELECT $1::timestamptz first,least(now(),app.day_start($2::date+1)) today,least(now(),app.day_start($2::date+1)) finish),
 ${linked}
 results AS (SELECT 'contacts' AS key,(SELECT count(*)::int FROM calls) n,count(*)::int wins,coalesce(sum(goods),0)::float8 sales,coalesce(sum(net_profit),0)::float8 profit FROM matched
 UNION ALL SELECT 'addons',(SELECT count(*)::int FROM extras),count(*)::int,coalesce(sum(goods),0)::float8,coalesce(sum(net_profit),0)::float8 FROM sold)
 SELECT * FROM results`,
      [since, end],
    )
  ).rows;
}
