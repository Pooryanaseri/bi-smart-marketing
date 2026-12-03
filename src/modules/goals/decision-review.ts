import type { PoolClient } from 'pg';
import type { PortfolioOffer } from '@/lib/goal-portfolio.mjs';
import { pendingSuggestionFilter } from '@/modules/suggestions';

export async function getDecisionInputs(db: PoolClient, gap: number) {
  const { rows } = await db.query<PortfolioOffer>(`
    WITH shortlist AS (
      SELECT s.id,s.title,s.customer_id AS customer,s.product_id AS product,
        s.expected_revenue::float8 AS revenue,s.expected_net_profit::float8 AS profit,s.expected_cost::float8 AS cost
      FROM public.smart_suggestions s JOIN public.customers c ON c.seller_id=s.seller_id AND c.id=s.customer_id
      LEFT JOIN public.products p ON p.seller_id=s.seller_id AND p.id=s.product_id
      WHERE ${pendingSuggestionFilter} AND s.expected_net_profit>0 AND s.expected_revenue>0 AND s.expected_cost>=0
        AND NOT c.archived_for_marketing AND (s.product_id IS NULL OR p.is_active)
        AND s.recommended_channel IN ('sms','email') AND (CASE s.recommended_channel WHEN 'sms' THEN c.consent_sms WHEN 'email' THEN c.consent_email ELSE false END)
      ORDER BY least($1::numeric,s.expected_revenue) DESC,s.expected_net_profit DESC,s.id LIMIT 12
    )
    SELECT s.*,coalesce((SELECT sum(e.quantity) FROM public.inventory_events e WHERE e.seller_id=app.current_seller_id()
      AND e.product_id=s.product),0)::int AS stock FROM shortlist s ORDER BY s.id`, [gap]);
  const settings = (await db.query(`SELECT owner_minutes_per_day AS minutes,
    (public.marketing_budget_status() ->> 'remaining')::float8 AS remaining FROM public.analytics_settings`)).rows[0];
  return { offers: rows, remaining: settings?.remaining as number | null | undefined, minutes: settings?.minutes as number | null | undefined };
}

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
