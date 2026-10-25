-- =============================================================================
-- 20261005000127_sales_weekly_join
-- Found by the 400-store load test (docs/operations.md): public.sales_weekly
-- (behind the nightly sales forecast) took 1.5 s a store, 40% of the night's
-- database time. Its last step joined the week grid to the aggregates on
-- coalesce(scope_id, …) expressions; with a materialized CTE estimated at 200
-- rows the planner merged on scope alone and filtered ~10M row pairs for a
-- store with 120 products. The scope key is now a plain column on both sides
-- (sid), so the join is on (scope, sid, wk). Same rows (checked: identical
-- md5 over all 19,311 rows of a test store), 1.4 s -> 0.17 s.
-- Down: the previous definition, verbatim.
-- =============================================================================

-- +migrate Up

CREATE OR REPLACE FUNCTION public.sales_weekly(p_as_of date, p_weeks integer DEFAULT 104)
 RETURNS TABLE(scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH bounds AS (
    SELECT x.last_week, x.first_week, app.day_start(x.first_week) AS t0, app.day_start(x.last_week + 7) AS t1, app.business_tz() AS tz
    FROM (SELECT app.week_start_sat(p_as_of) - 7 AS last_week,                       -- the last complete week
                 app.week_start_sat(p_as_of) - 7 * greatest(1, least(p_weeks, 260)) AS first_week) x
  ), lines AS (
    SELECT i.seller_id, (i.purchased_at AT TIME ZONE b.tz)::date AS day, i.id AS invoice_id,
           i.total_amount, i.net_profit AS invoice_profit, it.product_id, p.category_id,
           it.quantity, it.quantity * it.unit_price - it.discount_amount AS line_revenue, it.net_profit AS line_profit,
           -- 0074: wk inline, once per line (it was called for every line in each of the four groupings)
           (i.purchased_at AT TIME ZONE b.tz)::date - ((extract(dow FROM (i.purchased_at AT TIME ZONE b.tz)::date)::integer + 1) % 7) AS wk
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN bounds b
    WHERE i.status = 'completed'
      AND i.purchased_at >= b.t0 AND i.purchased_at < b.t1
  ), facts AS (
    -- seller: invoice totals (after wallet) once per invoice; units from the items
    SELECT 'seller' AS scope, NULL::uuid AS scope_id, wk AS wk,
           sum(total_amount) AS revenue, sum(invoice_profit) AS profit, 0::numeric AS units
      FROM (SELECT DISTINCT seller_id, invoice_id, wk, total_amount, invoice_profit FROM lines) inv GROUP BY 3
    UNION ALL SELECT 'seller', NULL, wk, 0, 0, sum(quantity) FROM lines GROUP BY 3
    UNION ALL SELECT 'category', category_id, wk, sum(line_revenue), sum(line_profit), sum(quantity) FROM lines WHERE category_id IS NOT NULL GROUP BY 2, 3
    UNION ALL SELECT 'product', product_id, wk, sum(line_revenue), sum(line_profit), sum(quantity) FROM lines GROUP BY 2, 3
  ), agg AS (
    -- 0127: the scope key as a plain column, so the final join is on (scope, sid, wk) and not a merge on scope alone
    SELECT scope, coalesce(scope_id, '00000000-0000-0000-0000-000000000000'::uuid) AS sid, wk, sum(revenue) AS revenue, sum(profit) AS profit, sum(units) AS units FROM facts GROUP BY 1, 2, 3
  ), scopes AS (
    -- each scope from its first week with a sale, so a new product is not padded with zeros
    SELECT scope, sid, min(wk) AS first_wk FROM agg GROUP BY 1, 2
  ), grid AS (
    SELECT s.scope, s.sid, nullif(s.sid, '00000000-0000-0000-0000-000000000000'::uuid) AS scope_id, g::date AS wk
    FROM scopes s CROSS JOIN bounds b CROSS JOIN LATERAL generate_series(s.first_wk, b.last_week, interval '7 days') g
  )
  SELECT g.scope, g.scope_id,
         CASE g.scope WHEN 'seller' THEN NULL
                      WHEN 'category' THEN (SELECT c.name FROM public.product_categories c WHERE c.id = g.scope_id)
                      ELSE (SELECT p.name FROM public.products p WHERE p.id = g.scope_id) END,
         m.metric, g.wk,
         coalesce(CASE m.metric WHEN 'revenue' THEN a.revenue WHEN 'net_profit' THEN a.profit ELSE a.units END, 0)
  FROM grid g
  LEFT JOIN agg a ON a.scope = g.scope AND a.sid = g.sid AND a.wk = g.wk
  CROSS JOIN (VALUES ('revenue'), ('net_profit'), ('units')) m(metric)
  ORDER BY 1, 2, 4, 5
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION public.sales_weekly(p_as_of date, p_weeks integer DEFAULT 104)
 RETURNS TABLE(scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH bounds AS (
    SELECT x.last_week, x.first_week, app.day_start(x.first_week) AS t0, app.day_start(x.last_week + 7) AS t1, app.business_tz() AS tz
    FROM (SELECT app.week_start_sat(p_as_of) - 7 AS last_week,                       -- the last complete week
                 app.week_start_sat(p_as_of) - 7 * greatest(1, least(p_weeks, 260)) AS first_week) x
  ), lines AS (
    SELECT i.seller_id, (i.purchased_at AT TIME ZONE b.tz)::date AS day, i.id AS invoice_id,
           i.total_amount, i.net_profit AS invoice_profit, it.product_id, p.category_id,
           it.quantity, it.quantity * it.unit_price - it.discount_amount AS line_revenue, it.net_profit AS line_profit,
           -- 0074: wk inline, once per line (it was called for every line in each of the four groupings)
           (i.purchased_at AT TIME ZONE b.tz)::date - ((extract(dow FROM (i.purchased_at AT TIME ZONE b.tz)::date)::integer + 1) % 7) AS wk
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN bounds b
    WHERE i.status = 'completed'
      AND i.purchased_at >= b.t0 AND i.purchased_at < b.t1
  ), facts AS (
    -- seller: invoice totals (after wallet) once per invoice; units from the items
    SELECT 'seller' AS scope, NULL::uuid AS scope_id, wk AS wk,
           sum(total_amount) AS revenue, sum(invoice_profit) AS profit, 0::numeric AS units
      FROM (SELECT DISTINCT seller_id, invoice_id, wk, total_amount, invoice_profit FROM lines) inv GROUP BY 3
    UNION ALL SELECT 'seller', NULL, wk, 0, 0, sum(quantity) FROM lines GROUP BY 3
    UNION ALL SELECT 'category', category_id, wk, sum(line_revenue), sum(line_profit), sum(quantity) FROM lines WHERE category_id IS NOT NULL GROUP BY 2, 3
    UNION ALL SELECT 'product', product_id, wk, sum(line_revenue), sum(line_profit), sum(quantity) FROM lines GROUP BY 2, 3
  ), agg AS (
    SELECT scope, scope_id, wk, sum(revenue) AS revenue, sum(profit) AS profit, sum(units) AS units FROM facts GROUP BY 1, 2, 3
  ), scopes AS (
    -- each scope from its first week with a sale, so a new product is not padded with zeros
    SELECT scope, scope_id, min(wk) AS first_wk FROM agg GROUP BY 1, 2
  ), grid AS (
    SELECT s.scope, s.scope_id, g::date AS wk
    FROM scopes s CROSS JOIN bounds b CROSS JOIN LATERAL generate_series(s.first_wk, b.last_week, interval '7 days') g
  )
  SELECT g.scope, g.scope_id,
         CASE g.scope WHEN 'seller' THEN NULL
                      WHEN 'category' THEN (SELECT c.name FROM public.product_categories c WHERE c.id = g.scope_id)
                      ELSE (SELECT p.name FROM public.products p WHERE p.id = g.scope_id) END,
         m.metric, g.wk,
         coalesce(CASE m.metric WHEN 'revenue' THEN a.revenue WHEN 'net_profit' THEN a.profit ELSE a.units END, 0)
  FROM grid g
  LEFT JOIN agg a ON a.scope = g.scope AND coalesce(a.scope_id, '00000000-0000-0000-0000-000000000000'::uuid) = coalesce(g.scope_id, '00000000-0000-0000-0000-000000000000'::uuid) AND a.wk = g.wk
  CROSS JOIN (VALUES ('revenue'), ('net_profit'), ('units')) m(metric)
  ORDER BY 1, 2, 4, 5
$function$;
