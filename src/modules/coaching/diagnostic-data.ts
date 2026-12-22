import type { PoolClient } from 'pg';
export type Week = {
  orders: number;
  goods: number;
  profit: number;
  discount: number;
  identified: number;
  returning: number;
  fresh: number;
  units: number;
  priced: number;
  missing: number;
  requests: number;
  pending: number;
  lost: number;
  expensive: number;
  matchedPrice: number;
  common: number;
  campaigns: number;
  cheaper: number;
  compared: number;
  stockDrop: number;
  stockValue?: number;
  recorded: boolean;
  active: number;
  reference?: number[];
};
export async function diagnosticWeeks(db: PoolClient, day: string) {
  // Same weekdays, no open day. Quantities use the same SKU in both windows.
  return (
    await db.query<Week>(
      `
 WITH periods AS (SELECT n,$1::date-7*(n+1) lo,$1::date-7*n hi FROM generate_series(0,1) n),
 reference_bounds AS MATERIALIZED (
   SELECT k,app.day_start($1::date-7*(k+1)) lo,app.day_start($1::date-7*k) hi
   FROM generate_series(2,5) k
 ),
 -- Aggregate first. Otherwise PostgreSQL can run recording_check for each invoice/week pair.
 reference_totals AS MATERIALIZED (
   SELECT b.k,sum(i.subtotal-i.discount_amount)::float8 amount
   FROM reference_bounds b JOIN public.v_valid_invoices i ON i.purchased_at>=b.lo AND i.purchased_at<b.hi
   WHERE i.status='completed' AND i.purchased_at >= (SELECT app.day_start($1::date-42))
     AND i.purchased_at < (SELECT app.day_start($1::date-14))
   GROUP BY b.k HAVING count(*)>=5 AND count(distinct (i.purchased_at AT TIME ZONE app.business_tz())::date)>=3
 ),
 sales AS MATERIALIZED(SELECT p.n,i.id,i.seller_id,i.customer_id,i.purchased_at,i.subtotal-i.discount_amount goods,i.discount_amount,i.net_profit
 FROM periods p JOIN public.v_valid_invoices i ON i.purchased_at>=app.day_start(p.lo) AND i.purchased_at<app.day_start(p.hi) WHERE i.status='completed'),
 buyers AS (SELECT DISTINCT s.n,s.customer_id,EXISTS(SELECT FROM public.v_valid_invoices old WHERE old.customer_id=s.customer_id AND old.seller_id=s.seller_id AND old.status='completed' AND old.purchased_at<app.day_start(p.lo)) back
 FROM sales s JOIN periods p USING(n) WHERE s.customer_id IS NOT NULL),
 items AS MATERIALIZED(SELECT s.n,it.product_id,sum(it.quantity) qty,sum(it.unit_price*it.quantity)/sum(it.quantity) price,
 count(distinct s.id) bills,bool_or(coalesce(it.cost_price,0)<=0) incomplete
 FROM sales s JOIN public.invoice_items it ON it.invoice_id=s.id AND it.seller_id=s.seller_id GROUP BY s.n,it.product_id),
 common_items AS (SELECT a.product_id,a.price current_price,b.price old_price,b.qty FROM items a JOIN items b USING(product_id) WHERE a.n=0 AND b.n=1),
 q AS MATERIALIZED(SELECT p.n,i.product_id,i.outcome,i.in_stock,i.followed_up_at,i.status FROM periods p JOIN public.inquiries i ON i.created_at>=app.day_start(p.lo) AND i.created_at<app.day_start(p.hi)),
 rivals AS (SELECT DISTINCT ON(p.n,t.id) p.n,t.product_id,o.price/(CASE WHEN t.currency='IRR' THEN 10 ELSE 1 END) price,o.availability
 FROM periods p JOIN public.competitor_price_observations o ON o.observed_at>=app.day_start(p.lo) AND o.observed_at<app.day_start(p.hi)
 JOIN public.competitor_tracking t ON t.id=o.tracking_id AND t.seller_id=o.seller_id WHERE t.status='active' ORDER BY p.n,t.id,o.observed_at DESC,o.id)
 SELECT CASE WHEN p.n=0 THEN ARRAY(
 SELECT amount FROM reference_totals
 WHERE (app.recording_check($1::date-7*(k+1),$1::date-7*k-1)->>'complete')::boolean
 ORDER BY k) END AS reference,
 count(s.id)::int orders,coalesce(sum(s.goods),0)::float8 goods,coalesce(sum(s.net_profit),0)::float8 profit,coalesce(sum(s.discount_amount),0)::float8 discount,
 count(s.customer_id)::int identified,count(distinct (s.purchased_at AT TIME ZONE app.business_tz())::date)::int active,
 (SELECT count(*)::int FROM buyers b WHERE b.n=p.n AND b.back) AS "returning",
 (SELECT count(*)::int FROM buyers b WHERE b.n=p.n AND NOT b.back) fresh,
 (SELECT coalesce(sum(qty),0)::float8 FROM items i WHERE i.n=p.n) units,
 (SELECT count(*)::int FROM items i WHERE i.n=p.n AND i.incomplete) missing,
 (SELECT count(*)::int FROM sales z WHERE z.n=p.n AND EXISTS(SELECT FROM public.invoice_items ii WHERE ii.invoice_id=z.id AND ii.seller_id=z.seller_id)) priced,
 (SELECT count(*)::int FROM q WHERE q.n=p.n) requests,
 (SELECT count(*)::int FROM q WHERE q.n=p.n AND q.outcome='too_expensive') expensive,
 (SELECT count(*)::int FROM q WHERE q.n=p.n AND q.followed_up_at IS NULL AND q.status='open') pending,
 (SELECT count(*)::int FROM q WHERE q.n=p.n AND (q.outcome='out_of_stock' OR q.in_stock=false)) lost,
 (SELECT count(distinct q.product_id)::int FROM q JOIN items old ON old.n=1 AND old.product_id=q.product_id LEFT JOIN items cur ON cur.n=0 AND cur.product_id=q.product_id WHERE q.n=p.n AND (q.outcome='out_of_stock' OR q.in_stock=false) AND coalesce(cur.qty,0)<old.qty) AS "stockDrop",
 (SELECT coalesce(sum(least(lost.n,greatest(0,old.qty-coalesce(cur.qty,0)))*old.price),0)::float8
 FROM (SELECT product_id,count(*) n FROM q WHERE q.n=p.n AND (outcome='out_of_stock' OR in_stock=false) GROUP BY product_id) lost
 JOIN items old ON old.product_id=lost.product_id AND old.n=1
 LEFT JOIN items cur ON cur.product_id=lost.product_id AND cur.n=0) AS "stockValue",
 (SELECT count(*)::int FROM common_items) AS common,
 (SELECT coalesce(sum(qty*CASE WHEN p.n=0 THEN current_price ELSE old_price END),0)::float8 FROM common_items) AS "matchedPrice",
 (SELECT count(distinct r.product_id)::int FROM rivals r JOIN items i USING(product_id,n) WHERE r.n=p.n AND availability='in_stock' AND r.price<i.price) cheaper,
 (SELECT count(distinct r.product_id)::int FROM rivals r JOIN items i USING(product_id,n) WHERE r.n=p.n AND availability='in_stock') compared,
 (SELECT count(distinct campaign_id)::int FROM public.campaign_logs c WHERE c.sent_at>=app.day_start(p.lo) AND c.sent_at<app.day_start(p.hi) AND c.status NOT IN ('failed','queued','suppressed')) campaigns,
 (app.recording_check(p.lo,p.hi-1)->>'complete')::boolean recorded
 FROM periods p LEFT JOIN sales s ON s.n=p.n GROUP BY p.n,p.lo,p.hi ORDER BY p.n`,
      [day],
    )
  ).rows;
}
