import type { PoolClient } from 'pg';
import type { Plan } from './index';

// Run only on a tenant-scoped connection. Count inclusive start, exclusive end in business time.
export async function countEvents(db: PoolClient, a: Plan) {
  const row = await db.query<{ n: number }>(
    `
   SELECT CASE $1::text
    WHEN 'contacts' THEN (SELECT count(*) FROM public.call_logs WHERE called_at>=p.start AND called_at<p.finish)
    WHEN 'addons' THEN (SELECT count(*) FROM public.till_addons WHERE created_at>=p.start AND created_at<p.finish)
    WHEN 'decisions' THEN (SELECT count(*) FROM public.insights WHERE decided_by=app.current_user_id() AND decided_at>=p.start AND decided_at<p.finish)
    WHEN 'close' THEN (SELECT count(*) FROM public.acc_cash_closes WHERE created_at>=p.start AND created_at<p.finish)
    WHEN 'expenses' THEN (SELECT count(*) FROM public.acc_entries e WHERE e.kind='expense'
      AND e.created_at>=p.start AND e.created_at<p.finish AND NOT EXISTS
      (SELECT FROM public.acc_entries r WHERE r.seller_id=e.seller_id AND r.reverses_id=e.id AND r.created_at<p.finish))
    WHEN 'stocktake' THEN (SELECT count(DISTINCT product_id) FROM public.inventory_events WHERE event_type='adjustment' AND created_at>=p.start AND created_at<p.finish)
    WHEN 'prices' THEN (SELECT count(DISTINCT (tracking_id,observed_at,price)) FROM public.competitor_price_observations WHERE price>0 AND (origin IN ('manual','csv') OR (origin LIKE 'adapter:%' AND availability='in_stock'))
       AND created_at>=p.start AND created_at<p.finish)
    WHEN 'inquiries' THEN (SELECT count(*) FROM public.inquiries WHERE created_at>=p.start AND created_at<p.finish)
    WHEN 'followup' THEN (SELECT count(*) FROM public.inquiries WHERE followed_up_at>=p.start AND followed_up_at<p.finish)
    WHEN 'reasons' THEN (SELECT count(*) FROM public.return_reasons WHERE created_at>=p.start AND created_at<p.finish)
    ELSE 0 END::int n
   FROM (SELECT $2::timestamptz AS start,least(now(),app.day_start($3::date+1)) AS finish) p`,
    [a.counter, a.since, a.due],
  );
  return row.rows[0].n;
}

export type CampaignSignal = {
  id: string;
  name: string;
  status: string | null;
  started: string;
  complete: boolean;
  treated: number | null;
  control: number | null;
  minimum: number | null;
  profit: number | null;
  low: number | null;
  high: number | null;
  revenue: number | null;
  revenueLow: number | null;
  revenueHigh: number | null;
};

// Only candidates that started during this plan, never accept client-supplied estimates.
// The original comparison stays at campaign level, even when the owner links it to a plan.
export async function planCampaigns(db: PoolClient, a: Plan, asOf: string, selected?: string) {
  if (!a.since) return [];
  return (
    await db.query<CampaignSignal>(
      `
 SELECT c.id,c.name,(c.starts_at AT TIME ZONE app.business_tz())::date::text AS started,
 o.outcome AS status, coalesce((o.evidence#>>'{window,complete}')::boolean,false) AS complete,
 (o.evidence#>>'{treatment,customers}')::int AS treated, (o.evidence#>>'{control,customers}')::int AS control,
 (o.evidence->>'min_group_size')::int AS minimum,
 (o.evidence->>'delta_net_profit')::float8 AS profit,
 (o.evidence#>>'{delta_net_profit_95,0}')::float8 AS low,
 (o.evidence#>>'{delta_net_profit_95,1}')::float8 AS high,
 (o.evidence->>'incremental_goods_revenue')::float8 AS revenue,
 (o.evidence#>>'{goods_revenue_95,0}')::float8 AS "revenueLow",
 (o.evidence#>>'{goods_revenue_95,1}')::float8 AS "revenueHigh"
 FROM public.campaigns c
 LEFT JOIN public.action_outcome_logs o ON o.seller_id=c.seller_id AND o.action_id=c.id AND o.action_type='campaign'
  AND (o.evidence->>'as_of')::date<=$3::date
 WHERE c.starts_at >= $1::timestamptz AND c.starts_at < least(now(),app.day_start($2::date+1),app.day_start($3::date+1))
 AND c.status IN ('running','completed','measured') AND ($4::uuid IS NULL OR c.id=$4)
 ORDER BY c.starts_at DESC,c.id LIMIT 30`,
      [a.since, a.due, asOf, selected ?? null],
    )
  ).rows;
}

export async function windowFacts(db: PoolClient, end: string) {
  const row = await db.query<{
    goods: number;
    orders: number;
    basket: number | null;
    weeklyProfit: number;
    newBuyers: number;
    returning: number;
    recorded: boolean;
    completeCosts: boolean;
    identified: boolean;
    history: boolean;
  }>(
    `
 WITH week AS MATERIALIZED(
 SELECT i.id,i.customer_id,i.subtotal-i.discount_amount goods,i.total_amount,i.net_profit
 FROM public.v_valid_invoices i WHERE i.status='completed' AND purchased_at>=app.day_start($1::date-6)
 AND purchased_at<app.day_start($1::date+1)
 ), customers AS (
 SELECT EXISTS(SELECT FROM public.v_valid_invoices i WHERE i.customer_id=c.customer_id
 AND i.status='completed' AND i.purchased_at<app.day_start($1::date-6)) returning_buyer
 FROM (SELECT DISTINCT customer_id FROM week WHERE customer_id IS NOT NULL) c)
 SELECT (app.recording_check($1::date-6,$1::date)->>'complete')::boolean AS recorded,
 count(*)::int orders,coalesce(sum(goods),0)::float8 goods,avg(total_amount)::float8 basket,
 coalesce(sum(net_profit),0)::float8 "weeklyProfit",
 (SELECT count(*)::int FROM customers WHERE returning_buyer) AS "returning",
 (SELECT count(*)::int FROM customers WHERE NOT returning_buyer) AS "newBuyers",
 count(*)=count(customer_id) AS identified,
 EXISTS(SELECT FROM public.v_valid_invoices WHERE status='completed' AND purchased_at<app.day_start($1::date-6)) AS history,
 coalesce(bool_and(EXISTS(SELECT FROM public.invoice_items it WHERE it.invoice_id=w.id)
 AND NOT EXISTS(SELECT FROM public.invoice_items it WHERE it.invoice_id=w.id AND (it.cost_price IS NULL OR it.cost_price<=0))),false) AS "completeCosts"
 FROM week w`,
    [end],
  );
  return row.rows[0];
}
