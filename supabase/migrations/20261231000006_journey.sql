-- +migrate Up
ALTER TABLE public.first_month DROP CONSTRAINT first_month_trade_check;
ALTER TABLE public.first_month ADD CONSTRAINT first_month_trade_check CHECK (trade IN ('fashion','grocery','beauty','salon','perfume','cafe','gold','home','service','project','credit','other'));

-- Attribute each receipt once, including competing requests across the left period boundary.
CREATE OR REPLACE FUNCTION app.inquiry_matches(lo timestamptz, hi timestamptz)
RETURNS TABLE(request_id uuid,sale uuid,conv boolean,exact_item boolean,mature boolean)
LANGUAGE sql STABLE SECURITY INVOKER SET search_path=''
AS $function$
 WITH requests AS (
   SELECT id,customer_id,product_id,created_at,converted_invoice_id,seller_id
   FROM public.inquiries WHERE seller_id=app.current_seller_id()
   AND created_at>=lo-interval '14 days' AND created_at<hi
 ), ranked AS (
   SELECT i.id request_id,v.id sale,v.purchased_at,match.same_product,
     v.purchased_at<i.created_at+interval '14 days' timely,
     row_number() over(partition by v.id order by
       (v.purchased_at<i.created_at+interval '14 days') desc,
       (v.id=i.converted_invoice_id) desc nulls last,match.same_product desc,i.created_at desc,i.id) priority
   FROM requests i JOIN public.v_valid_invoices v ON v.seller_id=i.seller_id AND v.customer_id=i.customer_id
   AND v.status='completed' AND v.purchased_at>=greatest(i.created_at,lo) AND v.purchased_at<hi
   AND (v.purchased_at<i.created_at+interval '14 days' OR v.id=i.converted_invoice_id)
   CROSS JOIN LATERAL (SELECT EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id
     AND it.invoice_id=v.id AND it.product_id=i.product_id) same_product) match
 ), chosen AS (
   SELECT DISTINCT ON (request_id) * FROM ranked WHERE priority=1
   ORDER BY request_id,timely DESC,same_product DESC,purchased_at,sale
 )
 SELECT i.id,c.sale,coalesce(c.timely,false),coalesce(c.same_product,false),i.created_at+interval '14 days'<=hi
 FROM requests i LEFT JOIN chosen c ON c.request_id=i.id WHERE i.created_at>=lo
$function$;
REVOKE ALL ON FUNCTION app.inquiry_matches(timestamptz,timestamptz) FROM PUBLIC,anon;
GRANT EXECUTE ON FUNCTION app.inquiry_matches(timestamptz,timestamptz) TO authenticated;

CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*,x.sale,x.conv,x.exact_item,x.mature
    FROM app.inquiry_matches(app.day_start(p_as_of-p_days),app.day_start(p_as_of)) x
    JOIN public.inquiries i ON i.id=x.request_id AND i.seller_id=app.current_seller_id()
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(customer_id)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q WHERE mature GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(customer_id)::int, count(*) FILTER (WHERE conv)::int FROM q WHERE mature GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.mature AND q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv AND mature),
    'mature',(SELECT count(*) FROM q WHERE mature),
    'eligible',(SELECT count(customer_id) FROM q WHERE mature),
    'buyers',(SELECT count(distinct customer_id) FROM q WHERE conv AND mature),
    'orders',(SELECT count(distinct sale) FROM q WHERE conv AND mature),
    'same_item',(SELECT count(*) FROM q WHERE conv AND mature AND exact_item),
    'alternative',(SELECT count(*) FROM q WHERE conv AND mature AND product_id IS NOT NULL AND NOT exact_item),
    'late',(SELECT count(*) FROM q WHERE sale IS NOT NULL AND NOT conv),
    'declared',(SELECT count(*) FROM q WHERE outcome='bought' AND sale IS NULL),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / nullif(n,0), 4), 'lo', round(case when n>0 then app.wilson_lo(x, n) end, 4), 'hi', round(case when n>0 then app.wilson_hi(x, n) end, 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a uniquely attributed completed invoice of the person within 14 days after a mature inquiry; '
            'lost demand = asked while out of stock')
$function$;

-- +migrate Down
CREATE OR REPLACE FUNCTION public.inquiry_report(p_as_of date, p_days integer DEFAULT 90)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH q AS (
    SELECT i.*, x.id AS sale, x.purchased_at<i.created_at+interval '14 days' AS conv,
      i.created_at+interval '14 days' <= app.day_start(p_as_of) mature,
      EXISTS(SELECT FROM public.invoice_items it WHERE it.seller_id=i.seller_id AND it.invoice_id=x.id AND it.product_id=i.product_id) exact_item
    FROM public.inquiries i
    LEFT JOIN LATERAL (
     SELECT v.id,v.purchased_at FROM public.v_valid_invoices v
     WHERE v.seller_id=i.seller_id AND v.customer_id=i.customer_id AND v.status='completed'
       AND v.purchased_at>=i.created_at AND v.purchased_at<app.day_start(p_as_of)
       AND (v.purchased_at<i.created_at+interval '14 days' OR v.id=i.converted_invoice_id)
     ORDER BY v.purchased_at,v.id LIMIT 1
    ) x ON true
    WHERE i.created_at >= app.day_start(p_as_of - p_days) AND i.created_at < app.day_start(p_as_of)
  ),
  dim AS (
    SELECT 'channel' AS d, channel AS k, count(*)::int AS n, count(*) FILTER (WHERE conv)::int AS x FROM q WHERE mature GROUP BY channel
    UNION ALL
    SELECT 'outcome', outcome, count(*)::int, count(*) FILTER (WHERE conv)::int FROM q WHERE mature GROUP BY outcome
  ),
  prod AS (
    SELECT coalesce(pr.name, q.product_text) AS product, q.product_id, count(*)::int AS asked,
           count(*) FILTER (WHERE q.outcome = 'out_of_stock' OR q.in_stock IS FALSE)::int AS out_of_stock,
           count(*) FILTER (WHERE q.outcome = 'too_expensive')::int AS too_expensive,
           count(*) FILTER (WHERE q.mature AND q.conv)::int AS converted,
           round(avg(q.quoted_price)) AS avg_quoted, max(pr.sale_price) AS price_now
    FROM q LEFT JOIN public.products pr ON pr.id = q.product_id
    GROUP BY 1, 2
  )
  SELECT jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'inquiries', (SELECT count(*) FROM q),
    'converted', (SELECT count(*) FROM q WHERE conv AND mature),
    'eligible',(SELECT count(*) FROM q WHERE mature),
    'buyers',(SELECT count(distinct customer_id) FROM q WHERE conv AND mature),
    'orders',(SELECT count(distinct sale) FROM q WHERE conv AND mature),
    'same_item',(SELECT count(*) FROM q WHERE conv AND mature AND exact_item),
    'alternative',(SELECT count(*) FROM q WHERE conv AND mature AND product_id IS NOT NULL AND NOT exact_item),
    'late',(SELECT count(*) FROM q WHERE sale IS NOT NULL AND NOT conv),
    'declared',(SELECT count(*) FROM q WHERE outcome='bought' AND sale IS NULL),
    'with_contact', (SELECT count(*) FROM q WHERE customer_id IS NOT NULL),
    'open', (SELECT count(*) FROM q WHERE status = 'open'),
    'by', coalesce((SELECT jsonb_agg(jsonb_build_object('dimension', d, 'key', k, 'inquiries', n, 'converted', x,
                      'rate', round(x::numeric / n, 4), 'lo', round(app.wilson_lo(x, n), 4), 'hi', round(app.wilson_hi(x, n), 4))
                      ORDER BY d, n DESC) FROM dim), '[]'::jsonb),
    'products', coalesce((SELECT jsonb_agg(to_jsonb(prod) ORDER BY prod.asked DESC, prod.product) FROM prod), '[]'::jsonb),
    'rule', 'converted = a valid completed invoice of the person within 14 days after a mature inquiry; '
            'lost demand = asked while out of stock')
$function$;

DROP FUNCTION app.inquiry_matches(timestamptz,timestamptz);
ALTER TABLE public.first_month DROP CONSTRAINT first_month_trade_check;
UPDATE public.first_month SET trade='other' WHERE trade IN ('salon','perfume');
ALTER TABLE public.first_month ADD CONSTRAINT first_month_trade_check CHECK (trade IN ('fashion','grocery','beauty','cafe','gold','home','service','project','credit','other'));
