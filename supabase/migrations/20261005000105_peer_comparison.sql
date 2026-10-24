-- =============================================================================
-- 20261005000105_peer_comparison
-- Peer comparison showed only once 5 active stores of the same trade existed,
-- and the trade was a free-text field ("پوشاک", "لباس" ...), so peers rarely
-- matched. The owner wants the comparison to be there.
-- - Peers are grouped by the business profile's industry (0093) when the store
--   has one, else by the free-text trade.
-- - A new group 'all' (every active store on the platform) gives a comparison
--   while the trade has fewer than 5 stores; it is labelled as such.
-- - Two more measures per group: repeat-purchase rate (customers of the last
--   365 days with 2+ valid purchases) and discount share (discounts / list
--   value of the period).
-- - The privacy floor stays: a group is visible only with 5 or more stores
--   (RLS on market_stats), so no single store's figures can be read, and a
--   smaller group does not reveal even its size.
-- - my_benchmark always returns the store's own figures.
-- Down: the previous functions; the 'all' rows and the new columns dropped.
-- =============================================================================

-- +migrate Up

ALTER TABLE public.market_stats ADD COLUMN repeat_rate numeric, ADD COLUMN discount_share numeric;
ALTER TABLE public.market_stats DROP CONSTRAINT market_stats_grouping_check;
ALTER TABLE public.market_stats ADD CONSTRAINT market_stats_grouping_check CHECK (grouping = ANY (ARRAY['industry'::text, 'industry_city'::text, 'industry_region'::text, 'all'::text]));

CREATE OR REPLACE FUNCTION public.refresh_market_stats(p_as_of date, p_days integer DEFAULT 28)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_rows integer;
BEGIN
  IF p_as_of IS NULL OR p_days NOT BETWEEN 7 AND 365 THEN
    RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023';
  END IF;
  DELETE FROM public.market_stats WHERE period_end = p_as_of;

  WITH sel AS (
    SELECT s.id, coalesce(b.industry_key, s.industry) AS industry, s.city, s.region
    FROM public.sellers s LEFT JOIN public.business_profiles b ON b.seller_id = s.id
    WHERE s.status = 'active'
  ), per_seller AS (
    SELECT sel.id, sel.industry, sel.city, sel.region,
           coalesce(sum(i.total_amount), 0) AS revenue, count(i.id) AS invoices,
           coalesce(sum(i.discount_amount), 0) AS discounts, coalesce(sum(i.subtotal), 0) AS list_value
    FROM sel
    LEFT JOIN public.v_valid_invoices i ON i.seller_id = sel.id AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
    GROUP BY sel.id, sel.industry, sel.city, sel.region
  ), repeaters AS (                                    -- customers of the last year with 2+ valid purchases
    SELECT x.seller_id, count(*) FILTER (WHERE x.n >= 2)::numeric / nullif(count(*), 0) AS repeat_rate
    FROM (SELECT i.seller_id, i.customer_id, count(*) AS n FROM public.v_valid_invoices i
           WHERE i.status = 'completed' AND i.customer_id IS NOT NULL
             AND i.purchased_at >= app.day_start(p_as_of - 365) AND i.purchased_at < app.day_start(p_as_of)
           GROUP BY 1, 2) x
    GROUP BY x.seller_id
  ), top_cat AS (                                      -- each seller's best category by revenue
    SELECT DISTINCT ON (it.seller_id) it.seller_id, c.name
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products pr ON pr.seller_id = it.seller_id AND pr.id = it.product_id
    JOIN public.product_categories c ON c.seller_id = pr.seller_id AND c.id = pr.category_id
    WHERE i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
    GROUP BY it.seller_id, c.name
    ORDER BY it.seller_id, sum(it.quantity * it.unit_price) DESC
  )
  INSERT INTO public.market_stats (grouping, industry, city, region, active_seller_count, average_daily_sales,
    average_weekly_sales, average_invoice_count, average_order_value, top_category, repeat_rate, discount_share, period_start, period_end)
  SELECT CASE WHEN GROUPING(ps.industry) = 1 THEN 'all' WHEN GROUPING(ps.city) = 0 THEN 'industry_city'
              WHEN GROUPING(ps.region) = 0 THEN 'industry_region' ELSE 'industry' END,
         CASE WHEN GROUPING(ps.industry) = 1 THEN '*' ELSE ps.industry END,
         CASE WHEN GROUPING(ps.city) = 0 THEN ps.city END,
         CASE WHEN GROUPING(ps.region) = 0 THEN ps.region END,
         count(*),
         round(avg(ps.revenue) / p_days, 0),
         round(avg(ps.revenue) / p_days * 7, 0),
         round(avg(ps.invoices), 1),
         CASE WHEN sum(ps.invoices) > 0 THEN round(sum(ps.revenue) / sum(ps.invoices), 0) END,
         mode() WITHIN GROUP (ORDER BY tc.name),       -- most common top category, not any seller's own figure
         round(avg(r.repeat_rate), 3),
         round(sum(ps.discounts) / nullif(sum(ps.list_value), 0), 3),
         p_as_of - p_days, p_as_of
  FROM per_seller ps
  LEFT JOIN top_cat tc ON tc.seller_id = ps.id
  LEFT JOIN repeaters r ON r.seller_id = ps.id
  GROUP BY GROUPING SETS ((ps.industry), (ps.industry, ps.city), (ps.industry, ps.region), ())
  HAVING (GROUPING(ps.industry) = 1 OR ps.industry IS NOT NULL)
     AND (GROUPING(ps.city) = 1 OR ps.city IS NOT NULL) AND (GROUPING(ps.region) = 1 OR ps.region IS NOT NULL);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN jsonb_build_object('period_end', p_as_of, 'days', p_days, 'groups', v_rows);
END
$function$;

CREATE OR REPLACE FUNCTION public.my_benchmark(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH me AS (
  SELECT coalesce(b.industry_key, s.industry) AS industry, s.city, s.region
  FROM public.sellers s LEFT JOIN public.business_profiles b ON b.seller_id = s.id LIMIT 1
),
latest AS (SELECT max(ms.period_end) AS period_end FROM public.market_stats ms WHERE ms.period_end <= p_as_of),
groups AS (                                            -- RLS shows only groups of 5+ stores
  SELECT ms.* FROM public.market_stats ms, me, latest
  WHERE ms.period_end = latest.period_end
    AND (ms.grouping = 'all'
      OR (ms.industry = me.industry AND (ms.grouping = 'industry'
        OR (ms.grouping = 'industry_city' AND ms.city = me.city)
        OR (ms.grouping = 'industry_region' AND ms.region = me.region))))
),
period AS (SELECT coalesce((SELECT max(g.period_start) FROM groups g), p_as_of - 28) AS ps,
                  coalesce((SELECT max(g.period_end) FROM groups g), p_as_of) AS pe),
mine AS (
  SELECT coalesce(sum(i.total_amount), 0) AS revenue, count(i.id) AS invoices,
         coalesce(sum(i.discount_amount), 0) AS discounts, coalesce(sum(i.subtotal), 0) AS list_value
  FROM public.v_valid_invoices i, period p
  WHERE i.status = 'completed' AND i.purchased_at >= app.day_start(p.ps) AND i.purchased_at < app.day_start(p.pe)
),
my_repeat AS (
  SELECT count(*) FILTER (WHERE x.n >= 2)::numeric / nullif(count(*), 0) AS r
  FROM (SELECT i.customer_id, count(*) AS n FROM public.v_valid_invoices i, period p
         WHERE i.status = 'completed' AND i.customer_id IS NOT NULL
           AND i.purchased_at >= app.day_start(p.pe - 365) AND i.purchased_at < app.day_start(p.pe) GROUP BY 1) x
)
SELECT jsonb_build_object(
  'available', EXISTS (SELECT 1 FROM groups),
  'reason', CASE WHEN (SELECT industry FROM me) IS NULL THEN 'industry_not_set'
                 WHEN NOT EXISTS (SELECT 1 FROM groups WHERE grouping <> 'all') THEN 'not_enough_sellers' END,
  'industry', (SELECT industry FROM me),
  'min_sellers', 5,
  'groups', coalesce((SELECT jsonb_agg(jsonb_build_object('grouping', g.grouping, 'industry', g.industry, 'city', g.city, 'region', g.region,
               'sellers', g.active_seller_count, 'average_daily_sales', g.average_daily_sales,
               'average_weekly_sales', g.average_weekly_sales, 'average_invoice_count', g.average_invoice_count,
               'average_order_value', g.average_order_value, 'top_category', g.top_category,
               'repeat_rate', g.repeat_rate, 'discount_share', g.discount_share,
               'period_start', g.period_start, 'period_end', g.period_end)
             ORDER BY CASE g.grouping WHEN 'industry_city' THEN 0 WHEN 'industry_region' THEN 1 WHEN 'industry' THEN 2 ELSE 3 END) FROM groups g), '[]'::jsonb),
  'mine', (SELECT jsonb_build_object('daily_sales', round(m.revenue / greatest(p.pe - p.ps, 1), 0),
             'weekly_sales', round(m.revenue / greatest(p.pe - p.ps, 1) * 7, 0), 'invoices', m.invoices,
             'average_order_value', CASE WHEN m.invoices > 0 THEN round(m.revenue / m.invoices, 0) END,
             'repeat_rate', round((SELECT r FROM my_repeat), 3),
             'discount_share', round(m.discounts / nullif(m.list_value, 0), 3),
             'period_start', p.ps, 'period_end', p.pe)
           FROM mine m, period p))
$function$;

-- +migrate Down

DELETE FROM public.market_stats WHERE grouping = 'all';
CREATE OR REPLACE FUNCTION public.refresh_market_stats(p_as_of date, p_days integer DEFAULT 28)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_rows integer;
BEGIN
  IF p_as_of IS NULL OR p_days NOT BETWEEN 7 AND 365 THEN
    RAISE EXCEPTION 'invalid period' USING ERRCODE = '22023';
  END IF;
  DELETE FROM public.market_stats WHERE period_end = p_as_of;

  WITH per_seller AS (
    SELECT s.id, s.industry, s.city, s.region,
           coalesce(sum(i.total_amount), 0) AS revenue, count(i.id) AS invoices
    FROM public.sellers s
    LEFT JOIN public.v_valid_invoices i ON i.seller_id = s.id AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
    WHERE s.status = 'active' AND s.industry IS NOT NULL
    GROUP BY s.id, s.industry, s.city, s.region
  ),
  top_cat AS (                                         -- each seller's best category by revenue
    SELECT DISTINCT ON (it.seller_id) it.seller_id, c.name
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products pr ON pr.seller_id = it.seller_id AND pr.id = it.product_id
    JOIN public.product_categories c ON c.seller_id = pr.seller_id AND c.id = pr.category_id
    WHERE i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
    GROUP BY it.seller_id, c.name
    ORDER BY it.seller_id, sum(it.quantity * it.unit_price) DESC
  )
  INSERT INTO public.market_stats (grouping, industry, city, region, active_seller_count, average_daily_sales,
    average_weekly_sales, average_invoice_count, average_order_value, top_category, period_start, period_end)
  SELECT CASE WHEN GROUPING(ps.city) = 0 THEN 'industry_city' WHEN GROUPING(ps.region) = 0 THEN 'industry_region' ELSE 'industry' END,
         ps.industry,
         CASE WHEN GROUPING(ps.city) = 0 THEN ps.city END,
         CASE WHEN GROUPING(ps.region) = 0 THEN ps.region END,
         count(*),
         round(avg(ps.revenue) / p_days, 0),
         round(avg(ps.revenue) / p_days * 7, 0),
         round(avg(ps.invoices), 1),
         CASE WHEN sum(ps.invoices) > 0 THEN round(sum(ps.revenue) / sum(ps.invoices), 0) END,
         mode() WITHIN GROUP (ORDER BY tc.name),       -- most common top category, not any seller's own figure
         p_as_of - p_days, p_as_of
  FROM per_seller ps
  LEFT JOIN top_cat tc ON tc.seller_id = ps.id
  GROUP BY GROUPING SETS ((ps.industry), (ps.industry, ps.city), (ps.industry, ps.region))
  HAVING (GROUPING(ps.city) = 1 OR ps.city IS NOT NULL) AND (GROUPING(ps.region) = 1 OR ps.region IS NOT NULL);
  GET DIAGNOSTICS v_rows = ROW_COUNT;
  RETURN jsonb_build_object('period_end', p_as_of, 'days', p_days, 'groups', v_rows);
END
$function$;

CREATE OR REPLACE FUNCTION public.my_benchmark(p_as_of date DEFAULT CURRENT_DATE)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH me AS (SELECT s.industry, s.city, s.region FROM public.sellers s LIMIT 1),
latest AS (
  SELECT max(ms.period_end) AS period_end FROM public.market_stats ms, me
  WHERE ms.industry = me.industry AND ms.period_end <= p_as_of
),
groups AS (
  SELECT ms.* FROM public.market_stats ms, me, latest
  WHERE ms.period_end = latest.period_end AND ms.industry = me.industry
    AND (ms.grouping = 'industry'
      OR (ms.grouping = 'industry_city' AND ms.city = me.city)
      OR (ms.grouping = 'industry_region' AND ms.region = me.region))
),
mine AS (
  SELECT coalesce(sum(i.total_amount), 0) AS revenue, count(i.id) AS invoices
  FROM public.v_valid_invoices i, groups g
  WHERE g.grouping = 'industry' AND i.status = 'completed'
    AND i.purchased_at >= app.day_start(g.period_start) AND i.purchased_at < app.day_start(g.period_end)
)
SELECT CASE
  WHEN (SELECT industry FROM me) IS NULL THEN jsonb_build_object('available', false, 'reason', 'industry_not_set')
  WHEN NOT EXISTS (SELECT 1 FROM groups) THEN jsonb_build_object('available', false, 'reason', 'not_enough_sellers', 'min_sellers', 5)
  ELSE jsonb_build_object('available', true,
    'groups', (SELECT jsonb_agg(jsonb_build_object('grouping', g.grouping, 'industry', g.industry, 'city', g.city, 'region', g.region,
                 'sellers', g.active_seller_count, 'average_daily_sales', g.average_daily_sales,
                 'average_weekly_sales', g.average_weekly_sales, 'average_invoice_count', g.average_invoice_count,
                 'average_order_value', g.average_order_value, 'top_category', g.top_category,
                 'period_start', g.period_start, 'period_end', g.period_end) ORDER BY g.grouping) FROM groups g),
    'mine', (SELECT jsonb_build_object('daily_sales', round(m.revenue / (g.period_end - g.period_start), 0),
               'weekly_sales', round(m.revenue / (g.period_end - g.period_start) * 7, 0), 'invoices', m.invoices,
               'average_order_value', CASE WHEN m.invoices > 0 THEN round(m.revenue / m.invoices, 0) END)
             FROM mine m, groups g WHERE g.grouping = 'industry'))
  END
$function$;

ALTER TABLE public.market_stats DROP CONSTRAINT market_stats_grouping_check;
ALTER TABLE public.market_stats ADD CONSTRAINT market_stats_grouping_check CHECK (("grouping" = ANY (ARRAY['industry'::text, 'industry_city'::text, 'industry_region'::text])));
ALTER TABLE public.market_stats DROP COLUMN IF EXISTS discount_share, DROP COLUMN IF EXISTS repeat_rate;
