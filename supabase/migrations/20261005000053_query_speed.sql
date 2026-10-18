-- =============================================================================
-- 20261005000053_query_speed
-- Page speed, measured first (warm, dev server): /forecast 3.1 s, /calendar
-- 1.9 s, /basket 0.8 s. The time was in three queries, fixed at the source
-- instead of caching (a cache could go stale):
-- - sales_forecast_accuracy: built 260 weeks of every series even with nothing
--   to check (1.0 s); now skipped when there is nothing to check (with
--   something to check it is unchanged: sales_weekly pads by its window).
-- - occasion_lead_effect: joined every day to the invoices through a per-row
--   function (0.36 s per event); now one grouped scan.
-- - category_discount_response: a correlated subquery per weekly row; now a
--   window mean per category.
-- - app.require_seller() (a membership check) in a WHERE clause ran once per
--   row: 182 ms vs 2 ms on the invoices. As a scalar subquery it runs once, in
--   occasion_lead_effect, category_discount_response, pending_decisions_summary
--   and uplift_features (PL/pgSQL functions already call it once).
-- - sales_weekly: the grid joined its weekly facts with IS NOT DISTINCT FROM,
--   which rules out a hash join (1.1 s for 26 weeks); now an equality on a
--   non-null stand-in for the seller scope's NULL scope_id - the same rows;
--   and the time zone and day boundaries are computed once, not per invoice
--   row (they were 870 ms of 910 ms).
-- - JIT: the planner over-estimates these report functions (set-returning
--   functions), so PostgreSQL compiled them with LLVM on every call: 16 ms of
--   work took 1.1 s. JIT only pays off for very large scans; it is turned off
--   for this database (new connections; Down resets it). Per-function SET was
--   not used because it stops the small SQL helpers from being inlined.
-- Results are identical (compared before/after on the dev data).
-- Down restores the three definitions exactly.
-- =============================================================================

-- +migrate Up

DO $$ BEGIN EXECUTE format('ALTER DATABASE %I SET jit = off', current_database()); END $$;

CREATE OR REPLACE FUNCTION public.sales_forecast_accuracy(p_as_of date)
 RETURNS TABLE(scope text, metric text, horizon_weeks integer, weeks integer, wape numeric, bias numeric, inside_band numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH f AS (
    SELECT DISTINCT ON (sf.scope, sf.scope_id, sf.metric, sf.week_start) sf.*
    FROM public.sales_forecasts sf
    WHERE sf.week_start + 7 <= p_as_of AND sf.as_of < sf.week_start + 7          -- made before the week was over
    ORDER BY sf.scope, sf.scope_id, sf.metric, sf.week_start, sf.as_of DESC
  ), j AS (
    SELECT f.scope, f.metric, f.horizon_weeks, f.yhat, f.lo, f.hi, a.value AS y
    -- nothing to check -> do not build five years of weekly series (the zero padding of sales_weekly depends on its
    -- window, so the window itself stays 260 weeks whenever there is something to check: identical results)
    FROM f JOIN public.sales_weekly(p_as_of, CASE WHEN EXISTS (SELECT 1 FROM f) THEN 260 ELSE 1 END) a
      ON a.scope = f.scope AND a.scope_id IS NOT DISTINCT FROM f.scope_id AND a.metric = f.metric AND a.week_start = f.week_start
  )
  SELECT scope, metric, horizon_weeks, count(*)::integer,
         round(sum(abs(yhat - y)) / nullif(sum(abs(y)), 0), 4),
         round(sum(yhat - y) / nullif(sum(abs(y)), 0), 4),
         round(avg(CASE WHEN y BETWEEN lo AND hi THEN 1 ELSE 0 END), 4)
  FROM j GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
$function$;

CREATE OR REPLACE FUNCTION public.occasion_lead_effect(p_last_date date, p_last_end date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH days AS (
    SELECT d::date AS day FROM generate_series(p_last_date - 49, coalesce(p_last_end, p_last_date), interval '1 day') d
  ), sales AS (
    SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(i.total_amount) AS r
    FROM public.v_valid_invoices i
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
      AND i.purchased_at >= app.day_start(p_last_date - 49) AND i.purchased_at < app.day_start(coalesce(p_last_end, p_last_date) + 1)
    GROUP BY 1
  ), rev AS (
    SELECT days.day, coalesce(sales.r, 0)::numeric AS r FROM days LEFT JOIN sales ON sales.day = days.day
  ), w AS (
    SELECT CASE WHEN day < p_last_date - 21 THEN 'baseline'
                WHEN day < p_last_date - 14 THEN 'week_3'
                WHEN day < p_last_date - 7 THEN 'week_2'
                WHEN day < p_last_date THEN 'week_1'
                ELSE 'event' END AS win, r
    FROM rev
  ), st AS (
    SELECT win, count(*) AS n, avg(r) AS m, coalesce(var_samp(r), 0) AS v FROM w GROUP BY win
  ), cmp AS (
    SELECT s.win, s.n, s.m, b.m AS bm, s.m - b.m AS d, sqrt(s.v / s.n + b.v / b.n) AS se
    FROM st s CROSS JOIN st b WHERE b.win = 'baseline' AND s.win <> 'baseline'
  ), lead AS (
    SELECT win FROM cmp WHERE win LIKE 'week_%' AND d - 1.96 * se > 0 ORDER BY win DESC LIMIT 1
  )
  SELECT jsonb_build_object(
    'last_occasion', p_last_date,
    'baseline_daily_revenue', round((SELECT m FROM st WHERE win = 'baseline'), 0),
    'windows', (SELECT jsonb_object_agg(win, jsonb_build_object('daily_revenue', round(m, 0), 'change_pct', CASE WHEN bm > 0 THEN round(100 * d / bm, 1) END,
                                        'significant', d - 1.96 * se > 0)) FROM cmp),
    'suggested_start_days_before', CASE (SELECT win FROM lead) WHEN 'week_3' THEN 21 WHEN 'week_2' THEN 14 WHEN 'week_1' THEN 7 END,
    'had_sales', (SELECT sum(r) FROM rev) > 0,
    'rule', 'earliest week before last year''s occasion whose daily revenue was above the 4-week baseline with 95% confidence')
$function$;

CREATE OR REPLACE FUNCTION public.category_discount_response(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(category_id uuid, category_name text, weeks integer, discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, units_change_per_10pp numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH lines AS (
    SELECT p.category_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed' AND p.category_id IS NOT NULL
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT category_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
    FROM lines GROUP BY 1, 2
  ), st AS (
    SELECT category_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - cmx) ^ 2) AS sxx
    FROM (SELECT wk.*, avg(x) OVER (PARTITION BY category_id) AS cmx FROM wk) wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (category_id) GROUP BY st.category_id, st.n, st.nd, st.mx, st.my, st.sxx
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (category_id) GROUP BY f.category_id, f.n, f.nd, f.mx, f.my, f.sxx, f.b
  )
  SELECT se.category_id, c.name, se.n, se.nd, round(se.mx::numeric, 2),
         round(se.b::numeric, 5), round((se.b - 1.96 * se.sb)::numeric, 5), round((se.b + 1.96 * se.sb)::numeric, 5),
         round((exp(10 * se.b) - 1)::numeric, 4),
         CASE WHEN se.n < 12 OR se.nd < 4 OR se.sb IS NULL THEN 'unknown'
              WHEN se.b - 1.96 * se.sb > 0 THEN 'responsive'
              WHEN se.b + 1.96 * se.sb <= 0.005 THEN 'unresponsive'
              ELSE 'unknown' END,
         jsonb_build_object('model', 'OLS ln(1 + weekly units) = a + b · weekly discount %', 'weeks', se.n, 'weeks_with_discount', se.nd,
                            'observational', 'discounts were not randomised: used only to withhold a discount, never to raise one',
                            'rule', 'unresponsive = upper 95% of b <= 0.005; responsive = lower 95% > 0; needs 12 weeks, 4 with discount')
  FROM se JOIN public.product_categories c ON c.id = se.category_id
  ORDER BY c.name
$function$;

CREATE OR REPLACE FUNCTION public.pending_decisions_summary()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'campaigns', (SELECT count(*) FROM public.campaigns WHERE seller_id = (SELECT app.require_seller()) AND status = 'pending_approval'),
    'suggestions', (SELECT count(*) FROM public.smart_suggestions WHERE seller_id = (SELECT app.require_seller()) AND status = 'pending_approval' AND expires_at > now()),
    'bundles', (SELECT count(*) FROM public.bundle_offers WHERE seller_id = (SELECT app.require_seller()) AND status = 'proposed'),
    'corrections', (SELECT count(*) FROM public.uplift_corrections WHERE seller_id = (SELECT app.require_seller()) AND status = 'proposed'),
    'referrals', (SELECT count(*) FROM public.referral_logs WHERE seller_id = (SELECT app.require_seller()) AND status = 'review'),
    'held_back', (SELECT count(*) FROM public.campaigns WHERE seller_id = (SELECT app.require_seller()) AND status = 'approved' AND decision_note = 'regate_non_incremental_profit'))
$function$;

CREATE OR REPLACE FUNCTION public.uplift_features(p_as_of date)
 RETURNS TABLE(customer_id uuid, features jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT r.customer_id,
         app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                               r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric)
  FROM public.customer_rfm(p_as_of) r
  WHERE r.seller_id = (SELECT app.require_seller())
$function$;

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
           it.quantity, it.quantity * it.unit_price - it.discount_amount AS line_revenue, it.net_profit AS line_profit
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN bounds b
    WHERE i.status = 'completed'
      AND i.purchased_at >= b.t0 AND i.purchased_at < b.t1
  ), facts AS (
    -- seller: invoice totals (after wallet) once per invoice; units from the items
    SELECT 'seller' AS scope, NULL::uuid AS scope_id, app.week_start_sat(day) AS wk,
           sum(total_amount) AS revenue, sum(invoice_profit) AS profit, 0::numeric AS units
      FROM (SELECT DISTINCT seller_id, invoice_id, day, total_amount, invoice_profit FROM lines) inv GROUP BY 3
    UNION ALL SELECT 'seller', NULL, app.week_start_sat(day), 0, 0, sum(quantity) FROM lines GROUP BY 3
    UNION ALL SELECT 'category', category_id, app.week_start_sat(day), sum(line_revenue), sum(line_profit), sum(quantity) FROM lines WHERE category_id IS NOT NULL GROUP BY 2, 3
    UNION ALL SELECT 'product', product_id, app.week_start_sat(day), sum(line_revenue), sum(line_profit), sum(quantity) FROM lines GROUP BY 2, 3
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

-- +migrate Down

DO $$ BEGIN EXECUTE format('ALTER DATABASE %I RESET jit', current_database()); END $$;

CREATE OR REPLACE FUNCTION public.sales_forecast_accuracy(p_as_of date)
 RETURNS TABLE(scope text, metric text, horizon_weeks integer, weeks integer, wape numeric, bias numeric, inside_band numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH f AS (
    SELECT DISTINCT ON (sf.scope, sf.scope_id, sf.metric, sf.week_start) sf.*
    FROM public.sales_forecasts sf
    WHERE sf.week_start + 7 <= p_as_of AND sf.as_of < sf.week_start + 7          -- made before the week was over
    ORDER BY sf.scope, sf.scope_id, sf.metric, sf.week_start, sf.as_of DESC
  ), j AS (
    SELECT f.scope, f.metric, f.horizon_weeks, f.yhat, f.lo, f.hi, a.value AS y
    FROM f JOIN public.sales_weekly(p_as_of, 260) a
      ON a.scope = f.scope AND a.scope_id IS NOT DISTINCT FROM f.scope_id AND a.metric = f.metric AND a.week_start = f.week_start
  )
  SELECT scope, metric, horizon_weeks, count(*)::integer,
         round(sum(abs(yhat - y)) / nullif(sum(abs(y)), 0), 4),
         round(sum(yhat - y) / nullif(sum(abs(y)), 0), 4),
         round(avg(CASE WHEN y BETWEEN lo AND hi THEN 1 ELSE 0 END), 4)
  FROM j GROUP BY 1, 2, 3 ORDER BY 1, 2, 3
$function$;

CREATE OR REPLACE FUNCTION public.occasion_lead_effect(p_last_date date, p_last_end date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH days AS (
    SELECT d::date AS day FROM generate_series(p_last_date - 49, coalesce(p_last_end, p_last_date), interval '1 day') d
  ), rev AS (
    SELECT days.day, coalesce(sum(i.total_amount), 0)::numeric AS r
    FROM days LEFT JOIN public.v_valid_invoices i
      ON i.seller_id = app.require_seller() AND i.status = 'completed'
     AND i.purchased_at >= app.day_start(days.day) AND i.purchased_at < app.day_start(days.day + 1)
    GROUP BY days.day
  ), w AS (
    SELECT CASE WHEN day < p_last_date - 21 THEN 'baseline'
                WHEN day < p_last_date - 14 THEN 'week_3'
                WHEN day < p_last_date - 7 THEN 'week_2'
                WHEN day < p_last_date THEN 'week_1'
                ELSE 'event' END AS win, r
    FROM rev
  ), st AS (
    SELECT win, count(*) AS n, avg(r) AS m, coalesce(var_samp(r), 0) AS v FROM w GROUP BY win
  ), cmp AS (
    SELECT s.win, s.n, s.m, b.m AS bm, s.m - b.m AS d, sqrt(s.v / s.n + b.v / b.n) AS se
    FROM st s CROSS JOIN st b WHERE b.win = 'baseline' AND s.win <> 'baseline'
  ), lead AS (
    SELECT win FROM cmp WHERE win LIKE 'week_%' AND d - 1.96 * se > 0 ORDER BY win DESC LIMIT 1
  )
  SELECT jsonb_build_object(
    'last_occasion', p_last_date,
    'baseline_daily_revenue', round((SELECT m FROM st WHERE win = 'baseline'), 0),
    'windows', (SELECT jsonb_object_agg(win, jsonb_build_object('daily_revenue', round(m, 0), 'change_pct', CASE WHEN bm > 0 THEN round(100 * d / bm, 1) END,
                                        'significant', d - 1.96 * se > 0)) FROM cmp),
    'suggested_start_days_before', CASE (SELECT win FROM lead) WHEN 'week_3' THEN 21 WHEN 'week_2' THEN 14 WHEN 'week_1' THEN 7 END,
    'had_sales', (SELECT sum(r) FROM rev) > 0,
    'rule', 'earliest week before last year''s occasion whose daily revenue was above the 4-week baseline with 95% confidence')
$function$;

CREATE OR REPLACE FUNCTION public.category_discount_response(p_as_of date, p_days integer DEFAULT 365)
 RETURNS TABLE(category_id uuid, category_name text, weeks integer, discounted_weeks integer, avg_discount_pct numeric, slope numeric, slope_lo numeric, slope_hi numeric, units_change_per_10pp numeric, verdict text, evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH lines AS (
    SELECT p.category_id, date_trunc('week', (i.purchased_at AT TIME ZONE app.business_tz())::date + 2) AS wk,
           it.quantity, it.quantity * it.unit_price AS gross, coalesce(it.discount_amount, 0) AS disc
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.seller_id = app.require_seller() AND i.status = 'completed' AND p.category_id IS NOT NULL
      AND i.purchased_at >= app.day_start(p_as_of - p_days) AND i.purchased_at < app.day_start(p_as_of)
  ), wk AS (
    SELECT category_id, wk, ln(1 + sum(quantity)) AS y, 100 * sum(disc) / nullif(sum(gross), 0) AS x
    FROM lines GROUP BY 1, 2
  ), st AS (
    SELECT category_id, count(*)::integer AS n, count(*) FILTER (WHERE x > 0.5)::integer AS nd, avg(x) AS mx, avg(y) AS my,
           sum((x - (SELECT avg(x) FROM wk w2 WHERE w2.category_id = wk.category_id)) ^ 2) AS sxx
    FROM wk GROUP BY 1
  ), fit AS (
    SELECT st.*, CASE WHEN st.sxx > 0 THEN sum((w.x - st.mx) * (w.y - st.my)) / st.sxx END AS b
    FROM st JOIN wk w USING (category_id) GROUP BY st.category_id, st.n, st.nd, st.mx, st.my, st.sxx
  ), se AS (
    SELECT f.*, CASE WHEN f.b IS NOT NULL AND f.n > 2 THEN sqrt(sum((w.y - (f.my + f.b * (w.x - f.mx))) ^ 2) / (f.n - 2) / f.sxx) END AS sb
    FROM fit f JOIN wk w USING (category_id) GROUP BY f.category_id, f.n, f.nd, f.mx, f.my, f.sxx, f.b
  )
  SELECT se.category_id, c.name, se.n, se.nd, round(se.mx::numeric, 2),
         round(se.b::numeric, 5), round((se.b - 1.96 * se.sb)::numeric, 5), round((se.b + 1.96 * se.sb)::numeric, 5),
         round((exp(10 * se.b) - 1)::numeric, 4),
         CASE WHEN se.n < 12 OR se.nd < 4 OR se.sb IS NULL THEN 'unknown'
              WHEN se.b - 1.96 * se.sb > 0 THEN 'responsive'
              WHEN se.b + 1.96 * se.sb <= 0.005 THEN 'unresponsive'
              ELSE 'unknown' END,
         jsonb_build_object('model', 'OLS ln(1 + weekly units) = a + b · weekly discount %', 'weeks', se.n, 'weeks_with_discount', se.nd,
                            'observational', 'discounts were not randomised: used only to withhold a discount, never to raise one',
                            'rule', 'unresponsive = upper 95% of b <= 0.005; responsive = lower 95% > 0; needs 12 weeks, 4 with discount')
  FROM se JOIN public.product_categories c ON c.id = se.category_id
  ORDER BY c.name
$function$;

CREATE OR REPLACE FUNCTION public.pending_decisions_summary()
 RETURNS jsonb
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT jsonb_build_object(
    'campaigns', (SELECT count(*) FROM public.campaigns WHERE seller_id = app.require_seller() AND status = 'pending_approval'),
    'suggestions', (SELECT count(*) FROM public.smart_suggestions WHERE seller_id = app.require_seller() AND status = 'pending_approval' AND expires_at > now()),
    'bundles', (SELECT count(*) FROM public.bundle_offers WHERE seller_id = app.require_seller() AND status = 'proposed'),
    'corrections', (SELECT count(*) FROM public.uplift_corrections WHERE seller_id = app.require_seller() AND status = 'proposed'),
    'referrals', (SELECT count(*) FROM public.referral_logs WHERE seller_id = app.require_seller() AND status = 'review'),
    'held_back', (SELECT count(*) FROM public.campaigns WHERE seller_id = app.require_seller() AND status = 'approved' AND decision_note = 'regate_non_incremental_profit'))
$function$;

CREATE OR REPLACE FUNCTION public.uplift_features(p_as_of date)
 RETURNS TABLE(customer_id uuid, features jsonb)
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  SELECT r.customer_id,
         app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                               r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric)
  FROM public.customer_rfm(p_as_of) r
  WHERE r.seller_id = app.require_seller()
$function$;

CREATE OR REPLACE FUNCTION public.sales_weekly(p_as_of date, p_weeks integer DEFAULT 104)
 RETURNS TABLE(scope text, scope_id uuid, scope_name text, metric text, week_start date, value numeric)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH bounds AS (
    SELECT app.week_start_sat(p_as_of) - 7 AS last_week,                       -- the last complete week
           app.week_start_sat(p_as_of) - 7 * greatest(1, least(p_weeks, 260)) AS first_week
  ), lines AS (
    SELECT i.seller_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, i.id AS invoice_id,
           i.total_amount, i.net_profit AS invoice_profit, it.product_id, p.category_id,
           it.quantity, it.quantity * it.unit_price - it.discount_amount AS line_revenue, it.net_profit AS line_profit
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    CROSS JOIN bounds b
    WHERE i.status = 'completed'
      AND i.purchased_at >= app.day_start(b.first_week) AND i.purchased_at < app.day_start(b.last_week + 7)
  ), facts AS (
    -- seller: invoice totals (after wallet) once per invoice; units from the items
    SELECT 'seller' AS scope, NULL::uuid AS scope_id, app.week_start_sat(day) AS wk,
           sum(total_amount) AS revenue, sum(invoice_profit) AS profit, 0::numeric AS units
      FROM (SELECT DISTINCT seller_id, invoice_id, day, total_amount, invoice_profit FROM lines) inv GROUP BY 3
    UNION ALL SELECT 'seller', NULL, app.week_start_sat(day), 0, 0, sum(quantity) FROM lines GROUP BY 3
    UNION ALL SELECT 'category', category_id, app.week_start_sat(day), sum(line_revenue), sum(line_profit), sum(quantity) FROM lines WHERE category_id IS NOT NULL GROUP BY 2, 3
    UNION ALL SELECT 'product', product_id, app.week_start_sat(day), sum(line_revenue), sum(line_profit), sum(quantity) FROM lines GROUP BY 2, 3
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
  LEFT JOIN agg a ON a.scope = g.scope AND a.scope_id IS NOT DISTINCT FROM g.scope_id AND a.wk = g.wk
  CROSS JOIN (VALUES ('revenue'), ('net_profit'), ('units')) m(metric)
  ORDER BY 1, 2, 4, 5
$function$;
