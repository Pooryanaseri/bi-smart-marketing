-- =============================================================================
-- 20261005000019_sales_report_and_benchmark
-- Phase 1 of the project prompt: sales and net-profit report, repeat-purchase
-- and return rates (PDF §18, §22), and the internal benchmark (PDF §16).
--
-- public.sales_summary(as_of, days): current period vs the previous one of the
--   same length, Tehran business days, valid invoices only (GR-08). Revenue,
--   net profit, margin, orders, AOV, customers, new vs returning customers,
--   repeat-purchase rate, return rate, discount cost, a daily series and the
--   top categories by net profit. SECURITY INVOKER: RLS scopes it to the caller.
--
-- public.market_stats + refresh_market_stats(as_of, days): nightly aggregates
--   per industry / industry+city / industry+region over all active sellers.
--   Only aggregates are stored (no seller id, no seller-level row). Privacy
--   rule of the prompt: a group with fewer than 5 active sellers is never shown
--   — enforced by RLS, so not even the count of a small group is visible.
-- public.my_benchmark(as_of): the caller's own figures next to the visible
--   groups of its industry.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION public.sales_summary(p_as_of date DEFAULT current_date, p_days integer DEFAULT 30)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
WITH b AS (
  SELECT app.day_start(p_as_of) AS cur_end,
         app.day_start(p_as_of - p_days) AS cur_start,
         app.day_start(p_as_of - 2 * p_days) AS prev_start
),
firsts AS (                                            -- first valid purchase of each customer
  SELECT i.customer_id, min(i.purchased_at) AS first_at
  FROM public.v_valid_invoices i CROSS JOIN b
  WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < b.cur_end
  GROUP BY i.customer_id
),
inv AS (
  SELECT i.*, CASE WHEN i.purchased_at >= b.cur_start THEN 'cur' ELSE 'prev' END AS period
  FROM public.v_valid_invoices i CROSS JOIN b
  WHERE i.purchased_at >= b.prev_start AND i.purchased_at < b.cur_end
),
per AS (
  SELECT p.period,
    count(*) FILTER (WHERE i.status = 'completed')                          AS orders,
    count(*) FILTER (WHERE i.status = 'returned')                           AS returned,
    coalesce(sum(i.total_amount) FILTER (WHERE i.status = 'completed'), 0)    AS revenue,
    coalesce(sum(i.net_profit) FILTER (WHERE i.status = 'completed'), 0)      AS net_profit,
    coalesce(sum(i.discount_amount) FILTER (WHERE i.status = 'completed'), 0) AS discount,
    count(DISTINCT i.customer_id) FILTER (WHERE i.status = 'completed')       AS customers,
    count(DISTINCT i.customer_id) FILTER (WHERE i.status = 'completed'
      AND f.first_at >= CASE p.period WHEN 'cur' THEN b.cur_start ELSE b.prev_start END) AS new_customers
  FROM (VALUES ('cur'), ('prev')) p(period)
  CROSS JOIN b
  LEFT JOIN inv i ON i.period = p.period
  LEFT JOIN firsts f ON f.customer_id = i.customer_id
  GROUP BY p.period
),
repeat AS (                                            -- lifetime, up to the end of the period
  SELECT count(*) FILTER (WHERE n >= 2)::numeric / nullif(count(*), 0) AS rate, count(*) AS buyers
  FROM (SELECT i.customer_id, count(*) AS n FROM public.v_valid_invoices i CROSS JOIN b
         WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < b.cur_end
         GROUP BY i.customer_id) x
),
days AS (
  SELECT d::date AS day FROM b, generate_series(p_as_of - p_days, p_as_of - 1, interval '1 day') d
),
daily AS (
  SELECT d.day,
         coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit, count(i.id) AS orders
  FROM days d
  LEFT JOIN inv i ON i.period = 'cur' AND i.status = 'completed'
    AND i.purchased_at >= app.day_start(d.day) AND i.purchased_at < app.day_start(d.day + 1)
  GROUP BY d.day
),
cats AS (
  SELECT coalesce(c.name, 'بدون دسته') AS category,
         sum(it.quantity * it.unit_price - it.discount_amount) AS revenue, sum(it.net_profit) AS net_profit
  FROM inv i
  JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
  JOIN public.products pr ON pr.seller_id = it.seller_id AND pr.id = it.product_id
  LEFT JOIN public.product_categories c ON c.seller_id = pr.seller_id AND c.id = pr.category_id
  WHERE i.period = 'cur' AND i.status = 'completed'
  GROUP BY 1
),
stats AS (
  SELECT jsonb_object_agg(per.period, jsonb_build_object(
    'revenue', per.revenue, 'net_profit', per.net_profit, 'orders', per.orders, 'discount_cost', per.discount,
    'margin', CASE WHEN per.revenue > 0 THEN round(per.net_profit / per.revenue, 4) END,
    'aov', CASE WHEN per.orders > 0 THEN round(per.revenue / per.orders, 0) END,
    'customers', per.customers, 'new_customers', per.new_customers,
    'returning_customers', per.customers - per.new_customers,
    'returning_share', CASE WHEN per.customers > 0 THEN round((per.customers - per.new_customers)::numeric / per.customers, 4) END,
    'returned_orders', per.returned,
    'return_rate', CASE WHEN per.orders + per.returned > 0 THEN round(per.returned::numeric / (per.orders + per.returned), 4) END)) AS j
  FROM per
)
SELECT jsonb_build_object(
  'as_of', p_as_of, 'days', p_days,
  'current', s.j -> 'cur', 'previous', s.j -> 'prev',
  'repeat_purchase_rate', round(r.rate, 4), 'buyers_lifetime', r.buyers,
  'daily', (SELECT jsonb_agg(jsonb_build_object('day', d.day, 'revenue', d.revenue, 'net_profit', d.net_profit, 'orders', d.orders) ORDER BY d.day) FROM daily d),
  'top_categories', (SELECT jsonb_agg(x ORDER BY x.net_profit DESC) FROM (SELECT * FROM cats ORDER BY net_profit DESC LIMIT 5) x),
  'definitions', jsonb_build_object(
    'source', 'v_valid_invoices: completed for sales; returned only for return_rate (GR-08)',
    'period', 'Tehran business days: [as_of - days, as_of) vs the same length before it',
    'net_profit', 'sum of invoice net_profit = items (quantity x price - discount - quantity x cost) - invoice discount',
    'new_customers', 'first valid purchase falls inside the period',
    'repeat_purchase_rate', 'customers with 2+ valid purchases / customers with 1+, lifetime up to as_of',
    'return_rate', 'returned / (completed + returned) invoices in the period'))
FROM stats s CROSS JOIN repeat r
$$;
REVOKE ALL ON FUNCTION public.sales_summary(date, integer) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.sales_summary(date, integer) TO authenticated;

-- ---------------------------------------------------------------------------
-- Internal benchmark (PDF §16)
-- ---------------------------------------------------------------------------
CREATE TABLE public.market_stats (
  id                    uuid NOT NULL DEFAULT gen_random_uuid() PRIMARY KEY,
  grouping              text NOT NULL CHECK (grouping IN ('industry', 'industry_city', 'industry_region')),
  industry              text NOT NULL,
  city                  text,
  region                text,
  active_seller_count   integer NOT NULL CHECK (active_seller_count > 0),
  average_daily_sales   numeric NOT NULL,
  average_weekly_sales  numeric NOT NULL,
  average_invoice_count numeric NOT NULL,
  average_order_value   numeric,
  top_category          text,
  period_start          date NOT NULL,
  period_end            date NOT NULL,
  generated_at          timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX market_stats_group_period_key
  ON public.market_stats (grouping, industry, coalesce(city, ''), coalesce(region, ''), period_end);
CREATE INDEX idx_market_stats_industry_period ON public.market_stats (industry, period_end DESC);
ALTER TABLE public.market_stats ENABLE ROW LEVEL SECURITY;
-- privacy rule of the prompt: groups of fewer than 5 active sellers are invisible
CREATE POLICY market_stats_k_anonymous_select ON public.market_stats FOR SELECT TO authenticated
  USING (active_seller_count >= 5);
REVOKE ALL ON public.market_stats FROM anon, authenticated;
GRANT SELECT ON public.market_stats TO authenticated;

-- Runs across all sellers, so it is a system path owned by the migration owner
-- (like the audit and consent triggers); only the nightly job (app_worker) may
-- call it, and it writes aggregates only.
CREATE FUNCTION public.refresh_market_stats(p_as_of date, p_days integer DEFAULT 28)
RETURNS jsonb
LANGUAGE plpgsql
SECURITY DEFINER
SET search_path = ''
AS $$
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
$$;
REVOKE ALL ON FUNCTION public.refresh_market_stats(date, integer) FROM PUBLIC, anon, authenticated;
GRANT EXECUTE ON FUNCTION public.refresh_market_stats(date, integer) TO app_worker;

-- The caller's own numbers for the same period, next to the visible groups.
CREATE FUNCTION public.my_benchmark(p_as_of date DEFAULT current_date)
RETURNS jsonb
LANGUAGE sql
STABLE
SECURITY INVOKER
SET search_path = ''
AS $$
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
$$;
REVOKE ALL ON FUNCTION public.my_benchmark(date) FROM PUBLIC, anon;
GRANT EXECUTE ON FUNCTION public.my_benchmark(date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.my_benchmark(date);
DROP FUNCTION IF EXISTS public.refresh_market_stats(date, integer);
DROP POLICY IF EXISTS market_stats_k_anonymous_select ON public.market_stats;
DROP TABLE IF EXISTS public.market_stats;          -- derived aggregates, recomputable from invoices
DROP FUNCTION IF EXISTS public.sales_summary(date, integer);
