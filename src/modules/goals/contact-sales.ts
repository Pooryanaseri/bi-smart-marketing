import type { PoolClient } from 'pg';

// Each invoice enters exactly one bucket. Touches observed after purchase,
// failed sends and unanswered calls cannot claim a purchase.
export async function getContactSales(db: PoolClient, start: string, asOf: string) {
  return (await db.query<{kind:string; invoices:number; revenue:number; returned:number; returned_value:number; return_handling:number|null}>(`
    WITH invoices AS (
      SELECT id,seller_id,customer_id,purchased_at,status,subtotal-discount_amount AS revenue
      FROM public.v_valid_invoices WHERE status IN ('completed','returned') AND purchased_at>=app.day_start($1::date)
        AND purchased_at<app.day_start($2::date+1)
    ), classified AS (
      SELECT i.status,i.revenue,s.return_cost_per_order, CASE WHEN counts.n=0 THEN 'none' WHEN counts.n>1 THEN 'overlap' ELSE counts.kind END AS kind
      FROM invoices i LEFT JOIN public.analytics_settings s ON s.seller_id=i.seller_id
      CROSS JOIN LATERAL (
        SELECT count(*) AS n,min(t.kind) AS kind FROM (
          SELECT DISTINCT l.campaign_id::text AS touch,'campaign' AS kind FROM public.campaign_logs l
          JOIN public.campaigns c ON c.seller_id=l.seller_id AND c.id=l.campaign_id
          WHERE l.seller_id=i.seller_id AND l.customer_id=i.customer_id AND l.sent_at<=i.purchased_at
            AND l.status NOT IN ('failed','suppressed','queued')
            AND i.purchased_at<l.sent_at+make_interval(days=>c.attribution_window_days)
          UNION ALL
          SELECT l.id::text,'personal' FROM public.call_logs l WHERE l.seller_id=i.seller_id AND l.customer_id=i.customer_id
            AND l.outcome NOT IN ('no_answer','wrong_number') AND l.called_at<=i.purchased_at AND i.purchased_at<l.called_at+interval '14 days'
        ) t
      ) counts
    ) SELECT kind,count(*) FILTER (WHERE status='completed')::int AS invoices,
      coalesce(sum(revenue) FILTER (WHERE status='completed'),0)::float8 AS revenue,
      count(*) FILTER (WHERE status='returned')::int AS returned,
      coalesce(sum(revenue) FILTER (WHERE status='returned'),0)::float8 AS returned_value,
      CASE WHEN count(*) FILTER (WHERE status='returned')=0 THEN 0
           ELSE sum(return_cost_per_order) FILTER (WHERE status='returned') END::float8 AS return_handling
      FROM classified GROUP BY kind ORDER BY kind`,
    [start,asOf])).rows;
}

// Keep the campaign (including grouped suggestions) as the measurement unit.
export async function getCampaignLedger(db: PoolClient, start: string, asOf: string) {
  return (await db.query<{id:string;name:string;planned:number;goods:number|null;low:number|null;high:number|null;cost:number|null;net:number|null;outcome:string|null}>(`
    SELECT c.id,c.name,sum(s.expected_net_profit)::float8 AS planned,
      (o.evidence->>'incremental_goods_revenue')::float8 AS goods,
      (o.evidence->'goods_revenue_95'->>0)::float8 AS low,
      (o.evidence->'goods_revenue_95'->>1)::float8 AS high,
      ((o.evidence->>'message_cost')::numeric+(o.evidence->>'wallet_cost')::numeric)::float8 AS cost,
      CASE WHEN o.outcome IN ('positive','not_positive') THEN (o.evidence->>'delta_net_profit')::float8 END AS net,o.outcome
    FROM public.campaigns c JOIN public.smart_suggestions s ON s.seller_id=c.seller_id AND s.campaign_id=c.id AND s.status='executed'
    LEFT JOIN public.action_outcome_logs o ON o.seller_id=c.seller_id AND o.action_type='campaign' AND o.action_id=c.id
    WHERE c.starts_at>=app.day_start($1::date) AND c.starts_at<app.day_start($2::date+1)
    GROUP BY c.id,o.id ORDER BY c.starts_at DESC,c.id LIMIT 20`,[start,asOf])).rows;
}
