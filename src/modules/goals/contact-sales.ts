import type { PoolClient } from 'pg';

// Each invoice enters exactly one bucket. Touches observed after purchase,
// failed sends and unanswered calls cannot claim a purchase.
export async function getContactSales(db: PoolClient, start: string, asOf: string) {
  return (await db.query<{kind:string; invoices:number; revenue:number}>(`
    WITH invoices AS (
      SELECT id,seller_id,customer_id,purchased_at,subtotal-discount_amount AS revenue
      FROM public.v_valid_invoices WHERE status='completed' AND purchased_at>=app.day_start($1::date)
        AND purchased_at<app.day_start($2::date+1)
    ), classified AS (
      SELECT i.revenue, CASE WHEN counts.n=0 THEN 'none' WHEN counts.n>1 THEN 'overlap' ELSE counts.kind END AS kind
      FROM invoices i CROSS JOIN LATERAL (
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
    ) SELECT kind,count(*)::int AS invoices,sum(revenue)::float8 AS revenue FROM classified GROUP BY kind ORDER BY kind`,
    [start,asOf])).rows;
}
