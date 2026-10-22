-- =============================================================================
-- 20261005000074_page_speed
-- Pages measured on a store with 50k customers and 300k invoices (production
-- build): /basket 47 s, /today 20 s, /kpi 8.5 s, /forecast 8.6 s, /customers/id
-- 8 s, /calendar 7.4 s, / 4.7 s. Fixed at the source, results unchanged
-- (each compared old vs new on that store and on the dev data):
-- - app.fisher_greater: terms by their recurrence; ln_gamma (a plpgsql loop)
--   once per call instead of six times per term: 1.3 s -> 14 ms per test
--   (441 reference values within 1.7e-13; /today and /basket run it per rule).
-- - occasion_lead_effect: the window's upper end was a per-row filter (last
--   year's occasion read every invoice up to today): 685 -> 37 ms per occasion.
-- - sales_summary: two passes over all invoices merged into one; the daily
--   series by equality on the business day (it called day_start twice for
--   every day x invoice pair): 2.3 s -> 0.5 s.
-- - sales_weekly: the week computed once per line (four calls): 5.7 -> 2.8 s.
-- - seasonal_profile: sales per category and day, the season from the day
--   table (persian_season ran per sale and season): 4.3 -> 1.1 s.
-- - customer_rfm_fast / customer_rfm_one: the nightly snapshot when nothing
--   it was computed from changed since (15-minute margin; today's new orders
--   do not count for an as-of-today analysis), else live. kpi_summary (it ran customer_rfm twice), campaign
--   submission, incentive and power estimates, suggestions, scoring and the
--   referral check use them. Index invoices (seller_id, updated_at).
-- - price_sensitivity_one: the customer page's score for one customer (it
--   computed every customer and kept one): 1.7 -> 0.2 s.
-- Down: previous definitions; the new functions and the index dropped.
-- =============================================================================

-- +migrate Up

/**
 * Is the seller's nightly RFM snapshot for p_as_of what customer_rfm(p_as_of) returns now? It is when it was computed for
 * that day and nothing it was computed from has changed since t' = computed_at - 15 minutes (the margin covers a
 * transaction that started before the snapshot and committed after it):
 * - no invoice changed after t', except invoices created after t' and dated p_as_of or later (today's new orders do not
 *   belong to an analysis "as of" today; a late return, a backdated import or a moved date do count; nothing deletes
 *   invoices), and
 * - no analytics setting of the seller changed after t'.
 * Otherwise customer_rfm_fast computes live. Measured: a fresh snapshot equals the live result for 49,096 of 49,096
 * customers (300k invoices); 2.7 s -> 0.2 s.
 */
CREATE FUNCTION app.rfm_snapshot_current(p_seller uuid, p_as_of date) RETURNS boolean LANGUAGE sql STABLE SET search_path = '' AS $$
  WITH t AS (SELECT min(m.computed_at) - interval '15 minutes' AS t, app.day_start(p_as_of) AS d0
               FROM public.customer_metrics_daily m WHERE m.seller_id = p_seller AND m.as_of = p_as_of)
  SELECT t.t IS NOT NULL
     AND NOT EXISTS (SELECT 1 FROM public.invoices i WHERE i.seller_id = p_seller AND i.updated_at > t.t
                        AND NOT (i.created_at > t.t AND i.purchased_at >= t.d0))
     AND NOT EXISTS (SELECT 1 FROM public.analytics_settings s WHERE s.seller_id = p_seller AND s.updated_at > t.t)
  FROM t
$$;

CREATE FUNCTION public.customer_rfm_fast(p_as_of date)
RETURNS TABLE(seller_id uuid, customer_id uuid, customer_code text, full_name text, marketing_consent boolean, first_purchase_at timestamp with time zone, last_purchase_at timestamp with time zone, lifetime_orders integer, recency_days integer, frequency integer, monetary numeric, net_profit numeric, aov numeric, ipi_days numeric, return_rate numeric, discount_ratio numeric, expected_next_purchase date, churn_probability numeric, clv numeric, satisfaction_score integer, monetary_threshold numeric, r_score integer, f_score integer, m_score integer, m_value numeric, segment text, evidence jsonb)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id();
BEGIN
  IF v_seller IS NOT NULL AND app.rfm_snapshot_current(v_seller, p_as_of) THEN
    RETURN QUERY SELECT m.seller_id, m.customer_id, cu.code, nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
             cu.marketing_consent AND NOT cu.archived_for_marketing, m.first_purchase_at, m.last_purchase_at, m.lifetime_orders, m.recency_days,
             m.frequency, m.monetary, m.net_profit, m.aov, m.ipi_days, m.return_rate, m.discount_ratio, m.expected_next_purchase,
             m.churn_probability, m.clv, m.satisfaction_score, m.monetary_threshold, m.r_score::integer, m.f_score::integer, m.m_score::integer,
             m.m_value, m.segment, m.evidence
        FROM public.customer_metrics_daily m
        JOIN public.customers cu ON cu.seller_id = m.seller_id AND cu.id = m.customer_id
       WHERE m.seller_id = v_seller AND m.as_of = p_as_of
       ORDER BY m.seller_id, m.monetary DESC, cu.code;
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM public.customer_rfm(p_as_of);
END $$;

/** One customer's row of customer_rfm(p_as_of): the snapshot row by its key when current (see above), else the live row. */
CREATE FUNCTION public.customer_rfm_one(p_as_of date, p_customer uuid)
RETURNS TABLE(seller_id uuid, customer_id uuid, customer_code text, full_name text, marketing_consent boolean, first_purchase_at timestamp with time zone, last_purchase_at timestamp with time zone, lifetime_orders integer, recency_days integer, frequency integer, monetary numeric, net_profit numeric, aov numeric, ipi_days numeric, return_rate numeric, discount_ratio numeric, expected_next_purchase date, churn_probability numeric, clv numeric, satisfaction_score integer, monetary_threshold numeric, r_score integer, f_score integer, m_score integer, m_value numeric, segment text, evidence jsonb)
LANGUAGE plpgsql STABLE SET search_path = '' AS $$
#variable_conflict use_column
DECLARE v_seller uuid := app.current_seller_id();
BEGIN
  IF v_seller IS NOT NULL AND app.rfm_snapshot_current(v_seller, p_as_of) THEN
    RETURN QUERY SELECT m.seller_id, m.customer_id, cu.code, nullif(btrim(concat_ws(' ', cu.first_name, cu.last_name)), ''),
             cu.marketing_consent AND NOT cu.archived_for_marketing, m.first_purchase_at, m.last_purchase_at, m.lifetime_orders, m.recency_days,
             m.frequency, m.monetary, m.net_profit, m.aov, m.ipi_days, m.return_rate, m.discount_ratio, m.expected_next_purchase,
             m.churn_probability, m.clv, m.satisfaction_score, m.monetary_threshold, m.r_score::integer, m.f_score::integer, m.m_score::integer,
             m.m_value, m.segment, m.evidence
        FROM public.customer_metrics_daily m
        JOIN public.customers cu ON cu.seller_id = m.seller_id AND cu.id = m.customer_id
       WHERE m.seller_id = v_seller AND m.as_of = p_as_of AND m.customer_id = p_customer;
    RETURN;
  END IF;
  RETURN QUERY SELECT * FROM public.customer_rfm(p_as_of) r WHERE r.customer_id = p_customer;
END $$;

REVOKE ALL ON FUNCTION app.rfm_snapshot_current(uuid, date), public.customer_rfm_fast(date), public.customer_rfm_one(date, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.rfm_snapshot_current(uuid, date) TO authenticated, app_definer, app_worker;
GRANT EXECUTE ON FUNCTION public.customer_rfm_fast(date), public.customer_rfm_one(date, uuid) TO authenticated, app_definer, app_worker;

-- "has any invoice of the seller changed since the snapshot": one index probe
CREATE INDEX idx_invoices_seller_updated_at ON public.invoices (seller_id, updated_at);


/** 0074: price_sensitivity's body, for every customer (p_customer NULL) or one (the customer page: 1.7 s -> 0.2 s). */
CREATE FUNCTION app.price_sensitivity_for(p_as_of date, p_customer uuid)
 RETURNS TABLE(seller_id uuid, customer_id uuid, orders integer, score numeric, band text, components jsonb, recommended_incentives text[], evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(a.price_sensitivity_min_orders, 3) AS min_orders,
           coalesce(a.price_sensitivity_high, 60) AS hi, coalesce(a.price_sensitivity_low, 30) AS lo,
           coalesce(m.max_discount_pct, 30) AS max_disc
    FROM (SELECT app.current_seller_id() AS sid) s
    LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
    LEFT JOIN public.messaging_settings m ON m.seller_id = s.sid
  ), inv AS (
    SELECT i.seller_id, i.customer_id, count(*) AS orders,
           count(*) FILTER (WHERE i.discount_amount > 0) AS discounted,
           avg(i.discount_amount / nullif(i.subtotal, 0)) FILTER (WHERE i.discount_amount > 0) AS depth
    FROM public.v_valid_invoices i
    WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < app.day_start(p_as_of)
      AND (p_customer IS NULL OR i.customer_id = p_customer)
    GROUP BY i.seller_id, i.customer_id
  ), wal AS (
    SELECT a.customer_id, sum(t.amount) AS credited,
           sum(t.amount - t.remaining_amount) - coalesce(sum(x.expired_or_reversed), 0) AS spent
    FROM public.wallet_accounts a
    JOIN public.wallet_transactions t ON t.seller_id = a.seller_id AND t.wallet_account_id = a.id AND t.transaction_type = 'credit'
                                     AND t.created_at < app.day_start(p_as_of) AND (p_customer IS NULL OR a.customer_id = p_customer)
    LEFT JOIN LATERAL (
      SELECT sum(al.amount) AS expired_or_reversed
      FROM public.wallet_allocations al JOIN public.wallet_transactions o ON o.id = al.transaction_id
      WHERE al.credit_transaction_id = t.id AND (o.transaction_type = 'expire' OR (o.transaction_type = 'reversal' AND o.direction = -1))
    ) x ON true
    GROUP BY a.customer_id
  ), sig AS (
    SELECT inv.*, cfg.*,
           inv.discounted::numeric / inv.orders AS d_ratio,
           least(1, coalesce(inv.depth, 0) / nullif(cfg.max_disc / 100, 0)) AS d_depth,
           CASE WHEN wal.credited > 0 THEN least(1, greatest(0, wal.spent / wal.credited)) END AS w_react,
           wal.credited, wal.spent
    FROM inv CROSS JOIN cfg LEFT JOIN wal ON wal.customer_id = inv.customer_id
  ), scored AS (
    SELECT sig.*,
      CASE WHEN sig.orders >= sig.min_orders THEN round(100 *
        (0.45 * sig.d_ratio + 0.35 * sig.d_depth + coalesce(0.20 * sig.w_react, 0))
        / (0.80 + CASE WHEN sig.w_react IS NULL THEN 0 ELSE 0.20 END), 1) END AS s
    FROM sig
  )
  SELECT sc.seller_id, sc.customer_id, sc.orders::integer, sc.s,
    CASE WHEN sc.s IS NULL THEN 'unknown' WHEN sc.s >= sc.hi THEN 'high' WHEN sc.s < sc.lo THEN 'low' ELSE 'medium' END,
    jsonb_build_object(
      'discount_ratio', round(sc.d_ratio, 4), 'full_price_ratio', round(1 - sc.d_ratio, 4),
      'discount_depth_pct', round(coalesce(sc.depth, 0) * 100, 2), 'discount_depth_score', round(sc.d_depth, 4),
      'wallet_reaction', round(sc.w_react, 4),
      'free_shipping_reaction', NULL, 'bundle_reaction', NULL),
    CASE WHEN sc.s IS NULL THEN ARRAY[]::text[]
         WHEN sc.s >= sc.hi THEN ARRAY['discount', 'wallet_credit', 'real_deadline']
         WHEN sc.s < sc.lo THEN ARRAY['exclusivity', 'vip_service', 'new_product_notice', 'gift_wrap']
         ELSE ARRAY['bundle', 'free_shipping', 'service_perk'] END,
    jsonb_build_object(
      'orders', sc.orders, 'discounted_orders', sc.discounted, 'min_orders', sc.min_orders,
      'wallet_credited', sc.credited, 'wallet_spent', sc.spent, 'max_discount_pct', sc.max_disc,
      'weights', jsonb_build_object('discount_ratio', 0.45, 'discount_depth', 0.35, 'wallet_reaction', 0.20),
      'bands', jsonb_build_object('high_from', sc.hi, 'low_below', sc.lo),
      'unavailable', jsonb_build_object('free_shipping_reaction', 'no free-shipping offers are recorded yet',
                                        'bundle_reaction', 'no bundle offers are recorded yet'),
      'reason', CASE WHEN sc.s IS NULL THEN 'insufficient_history' END,
      'formula', '100 x Σ w·signal / Σ w over available signals')
  FROM scored sc
$function$;

CREATE FUNCTION public.price_sensitivity_one(p_as_of date, p_customer uuid)
 RETURNS TABLE(seller_id uuid, customer_id uuid, orders integer, score numeric, band text, components jsonb, recommended_incentives text[], evidence jsonb)
 LANGUAGE sql STABLE SET search_path TO ''
AS $function$ SELECT * FROM app.price_sensitivity_for(p_as_of, p_customer) $function$;
REVOKE ALL ON FUNCTION app.price_sensitivity_for(date, uuid), public.price_sensitivity_one(date, uuid) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION app.price_sensitivity_for(date, uuid), public.price_sensitivity_one(date, uuid) TO authenticated, app_definer;
CREATE OR REPLACE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE STRICT
 SET search_path TO ''
AS $function$
  -- 0074: terms by the recurrence P(x+1)/P(x) = (na-x)(nb-x) / ((x+1)(n-na-nb+x+1)): ln_gamma (a plpgsql Lanczos loop) only for
  -- the first term instead of six calls per term; the first term is computed once (OFFSET 0 keeps it from being inlined into
  -- every row). Terms below e^-700 add nothing to a probability and are left out (0072).
  SELECT least(1, coalesce(sum(exp(t.lp)) FILTER (WHERE t.lp > -700), 0))
  FROM (SELECT r.lo, r.hi, (app.ln_gamma(p_na + 1) - app.ln_gamma(r.lo + 1) - app.ln_gamma(p_na - r.lo + 1))
                         + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - r.lo + 1) - app.ln_gamma(p_n - p_na - p_nb + r.lo + 1))
                         - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1)) AS lp0
          FROM (SELECT greatest(p_a, p_nb - (p_n - p_na), 0) AS lo, least(p_na, p_nb) AS hi) r
         WHERE r.lo <= r.hi
        OFFSET 0) b,
       LATERAL (SELECT b.lp0 + coalesce(sum(s.step) OVER (ORDER BY s.x ROWS BETWEEN UNBOUNDED PRECEDING AND 1 PRECEDING), 0) AS lp
                FROM (SELECT x, CASE WHEN x < b.hi THEN ln((p_na - x)::float8) + ln((p_nb - x)::float8) - ln((x + 1)::float8)
                                                         - ln((p_n - p_na - p_nb + x + 1)::float8) ELSE 0 END AS step
                      FROM generate_series(b.lo, b.hi) x) s) t
$function$;
CREATE OR REPLACE FUNCTION public.occasion_lead_effect(p_last_date date, p_last_end date DEFAULT NULL::date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH days AS (
    SELECT d::date AS day FROM generate_series(p_last_date - 49, coalesce(p_last_end, p_last_date), interval '1 day') d
  ), bounds AS MATERIALIZED (
    -- 0074: both ends computed once, so both bound the index scan (the upper one was a per-row filter: an occasion of last
    -- year read every invoice up to today; 685 ms -> 37 ms on 300k invoices)
    SELECT app.day_start(p_last_date - 49) AS t0, app.day_start(coalesce(p_last_end, p_last_date) + 1) AS t1
  ), sales AS (
    SELECT (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(i.total_amount) AS r
    FROM public.v_valid_invoices i CROSS JOIN bounds b
    WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
      AND i.purchased_at >= b.t0 AND i.purchased_at < b.t1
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
    SELECT s.win, s.n, s.m, b.m AS bm, s.m - b.m AS d, sqrt(s.v / s.n + b.v / b.n) AS se,
           -- Welch-Satterthwaite df; two-sided 95%, Bonferroni over the three lead weeks (z 2.394) or 1.96 for the event itself
           app.t_crit(CASE WHEN s.win LIKE 'week_%' THEN 2.393980 ELSE 1.959964 END,
                      CASE WHEN s.v / s.n + b.v / b.n > 0
                           THEN (s.v / s.n + b.v / b.n) ^ 2 / ((s.v / s.n) ^ 2 / greatest(s.n - 1, 1) + (b.v / b.n) ^ 2 / greatest(b.n - 1, 1)) END) AS t
    FROM st s CROSS JOIN st b WHERE b.win = 'baseline' AND s.win <> 'baseline'
  ), hist AS (
    -- a seller who only started selling inside the window has an empty baseline, not a quiet one
    SELECT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
                    AND i.purchased_at < app.day_start(p_last_date - 49)) AS ok
  ), lead AS (
    SELECT win FROM cmp, hist WHERE hist.ok AND win LIKE 'week_%' AND d - t * se > 0 ORDER BY win DESC LIMIT 1
  )
  SELECT jsonb_build_object(
    'last_occasion', p_last_date,
    'baseline_daily_revenue', round((SELECT m FROM st WHERE win = 'baseline'), 0),
    'windows', (SELECT jsonb_object_agg(win, jsonb_build_object('daily_revenue', round(m, 0), 'change_pct', CASE WHEN bm > 0 THEN round(100 * d / bm, 1) END,
                                        'significant', (SELECT ok FROM hist) AND d - t * se > 0)) FROM cmp),
    'history_before_window', (SELECT ok FROM hist),
    'suggested_start_days_before', CASE (SELECT win FROM lead) WHEN 'week_3' THEN 21 WHEN 'week_2' THEN 14 WHEN 'week_1' THEN 7 END,
    'had_sales', (SELECT sum(r) FROM rev) > 0,
    'rule', 'earliest week before last year''s occasion whose daily revenue was above the 4-week baseline (Welch t, 95%, Bonferroni over 3 weeks); needs sales before the window')
$function$;
CREATE OR REPLACE FUNCTION public.sales_summary(p_as_of date DEFAULT CURRENT_DATE, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
WITH b AS (
  SELECT app.day_start(p_as_of) AS cur_end,
         app.day_start(p_as_of - p_days) AS cur_start,
         app.day_start(p_as_of - 2 * p_days) AS prev_start
),
life AS MATERIALIZED (                                 -- 0074: first valid purchase and lifetime count of each customer, one pass
  SELECT i.customer_id, min(i.purchased_at) AS first_at, count(*) AS n
  FROM public.v_valid_invoices i CROSS JOIN b
  WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < b.cur_end
  GROUP BY i.customer_id
),
inv AS (
  SELECT i.*, CASE WHEN i.purchased_at >= b.cur_start THEN 'cur' ELSE 'prev' END AS period,
         (i.purchased_at AT TIME ZONE app.business_tz())::date AS day   -- 0074: the business day, once per invoice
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
  LEFT JOIN life f ON f.customer_id = i.customer_id
  GROUP BY p.period
),
repeat AS (                                            -- lifetime, up to the end of the period
  SELECT count(*) FILTER (WHERE n >= 2)::numeric / nullif(count(*), 0) AS rate, count(*) AS buyers
  FROM life x
),
days AS (
  SELECT d::date AS day FROM b, generate_series(p_as_of - p_days, p_as_of - 1, interval '1 day') d
),
daily AS (
  SELECT d.day,
         coalesce(sum(i.total_amount), 0) AS revenue, coalesce(sum(i.net_profit), 0) AS net_profit, count(i.id) AS orders
  FROM days d
  -- 0074: equality on the business day (the same rows as [day_start(day), day_start(day + 1)), without two calls per pair)
  LEFT JOIN inv i ON i.period = 'cur' AND i.status = 'completed' AND i.day = d.day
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
CREATE OR REPLACE FUNCTION public.seasonal_profile(p_as_of date)
 RETURNS TABLE(category_id uuid, category_name text, season text, units numeric, revenue numeric, covered_days integer, occurrences integer, units_per_day numeric, season_index numeric, declared_season text, confidence text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH sales AS (
    -- 0074: one row per category and day (all that is used below), not one per sold line
    SELECT p.category_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, sum(it.quantity) AS quantity,
           sum(it.quantity * it.unit_price - it.discount_amount) AS revenue
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) AND p.category_id IS NOT NULL
    GROUP BY 1, 2
  ), span AS (
    SELECT min(day) AS first_day FROM sales
  ), days AS (
    SELECT d::date AS day, app.persian_season(d::date) AS season,
           -- a season occurrence = the solar year it starts in (winter spans two Gregorian years)
           extract(year FROM d::date - 79)::integer AS solar_year
    FROM span CROSS JOIN LATERAL generate_series(span.first_day, p_as_of - 1, interval '1 day') d
  ), cover AS (
    -- an occurrence needs at least 30 covered days of that season in that solar year
    SELECT season, sum(n)::integer AS covered_days, count(*) FILTER (WHERE n >= 30)::integer AS occurrences
    FROM (SELECT season, solar_year, count(*) AS n FROM days GROUP BY 1, 2) y GROUP BY 1
  ), cats AS (
    SELECT c.id, c.name,
           (SELECT mode() WITHIN GROUP (ORDER BY pr.season) FROM public.products pr WHERE pr.seller_id = c.seller_id AND pr.category_id = c.id AND pr.season IS NOT NULL) AS declared
    FROM public.product_categories c WHERE EXISTS (SELECT 1 FROM sales s WHERE s.category_id = c.id)
  ), per AS (
    SELECT ca.id, ca.name, cv.season, cv.covered_days, cv.occurrences, ca.declared,
           coalesce(sum(s.quantity), 0)::numeric AS units, coalesce(sum(s.revenue), 0) AS revenue
    FROM cats ca CROSS JOIN cover cv
    -- 0074: the season of a sale from its calendar day (computed once per day in days), not per sale and season
    LEFT JOIN (sales s JOIN days dd ON dd.day = s.day) ON s.category_id = ca.id AND dd.season = cv.season
    GROUP BY ca.id, ca.name, cv.season, cv.covered_days, cv.occurrences, ca.declared
  )
  SELECT id, name, season, units, revenue, covered_days, occurrences,
         round(units / nullif(covered_days, 0), 4),
         round((units / nullif(covered_days, 0)) / nullif(sum(units) OVER (PARTITION BY id) / nullif(sum(covered_days) OVER (PARTITION BY id), 0), 0), 3),
         declared,
         CASE WHEN covered_days < 45 THEN 'insufficient' WHEN occurrences < 2 THEN 'low' ELSE 'medium' END
  FROM per ORDER BY name, CASE season WHEN 'spring' THEN 1 WHEN 'summer' THEN 2 WHEN 'autumn' THEN 3 ELSE 4 END
$function$;
CREATE OR REPLACE FUNCTION public.price_sensitivity(p_as_of date)
 RETURNS TABLE(seller_id uuid, customer_id uuid, orders integer, score numeric, band text, components jsonb, recommended_incentives text[], evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$ SELECT * FROM app.price_sensitivity_for(p_as_of, NULL) $function$;
CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm_fast(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm_fast(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms * app.sms_parts(cp.message, ms.sms_footer_chars) WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase from their own purchase history / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers, 'seller_median_fallback', s.predicted_fallback)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;
CREATE OR REPLACE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_upl      jsonb;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
  v_claims   text[];
  v_power    jsonb;
  v_upl_tgt  text;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'draft' THEN
    RETURN jsonb_build_object('accepted', false, 'reason', 'not_draft', 'status', c.status);
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.daily_message_cap := 3; s.cost_per_message_sms := 100; s.cost_per_message_email := 20;
    s.cost_per_message_push := 0; s.high_risk_threshold := 70; s.max_discount_pct := 30;
    s.large_discount_pct := 15; s.bulk_audience_threshold := 100; s.min_group_size := 10;
    s.unproven_uplift_cap_pp := 10;
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
  v_claims := app.message_claims(c.message);
  IF v_reason IS NULL AND c.incentive_discount_pct > s.max_discount_pct THEN
    v_reason := 'discount_above_max';
  END IF;
  IF v_reason IS NOT NULL THEN
    UPDATE public.campaigns SET decision_note = v_reason WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', v_reason);
  END IF;

  -- Uplift targeting (migration 0045): only when the campaign asks for it (inclusion_rules.min_predicted_uplift_pp)
  -- AND a validated uplift model scored customers in the last 14 days; otherwise the rule is not applied (and says so).
  v_upl_tgt := CASE
    WHEN c.inclusion_rules ->> 'min_predicted_uplift_pp' IS NULL THEN 'off'
    WHEN NOT EXISTS (SELECT 1 FROM public.ml_models m WHERE m.seller_id = v_seller AND m.model_key = 'uplift_tlearner' AND m.status = 'champion')
      OR NOT EXISTS (SELECT 1 FROM public.uplift_scores u WHERE u.seller_id = v_seller AND u.as_of > p_as_of - 14 AND u.as_of <= p_as_of)
      THEN 'no_validated_model'
    ELSE 'applied' END;

  -- Audience snapshot (rebuilt on every submit while in draft; groups are a pure
  -- function of campaign and customer, so they never change between rebuilds).
  DELETE FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment
  FROM public.customer_rfm_fast(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN LATERAL (
    SELECT CASE
      -- global holdout (0043): a stable random share of customers gets no marketing at all
      WHEN app.in_global_holdout(v_seller, r.customer_id) THEN 'global_holdout'
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      -- message fatigue (0047): N messages in a row without a purchase -> a cooldown
      WHEN app.is_fatigued(v_seller, r.customer_id, app.day_start(p_as_of)) THEN 'message_fatigue'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- self-correction (migration 0036): an objective × segment the owner suppressed after it measured unprofitable
      WHEN app.uplift_suppressed(v_seller, c.objective, r.segment, p_as_of) THEN 'uplift_suppressed'
      -- uplift model (0045): the message is not expected to change this customer's behaviour enough
      WHEN v_upl_tgt = 'applied' AND EXISTS (
        SELECT 1 FROM public.uplift_scores u WHERE u.seller_id = v_seller AND u.customer_id = r.customer_id
           AND u.uplift_pp < (c.inclusion_rules ->> 'min_predicted_uplift_pp')::numeric) THEN 'low_predicted_uplift'
      -- frequency protection across campaigns (exclusion_rules.recently_messaged_days)
      WHEN (c.exclusion_rules ->> 'recently_messaged_days') IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.campaign_logs l
         WHERE l.seller_id = v_seller AND l.customer_id = r.customer_id AND l.campaign_id <> c.id
           AND l.status NOT IN ('suppressed', 'failed')
           AND l.queued_at > app.day_start(p_as_of) - make_interval(days => (c.exclusion_rules ->> 'recently_messaged_days')::integer))
        THEN 'recently_messaged'
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    -- inclusion (PDF §13): segments (empty = any), explicit customers, recency range, minimum orders, cities
    AND (jsonb_array_length(c.audience -> 'segments') = 0
         OR r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments')))
    AND (c.inclusion_rules -> 'customer_ids' IS NULL
         OR r.customer_id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids')))
    AND (c.inclusion_rules ->> 'min_recency_days' IS NULL OR r.recency_days >= (c.inclusion_rules ->> 'min_recency_days')::integer)
    AND (c.inclusion_rules ->> 'max_recency_days' IS NULL OR r.recency_days <= (c.inclusion_rules ->> 'max_recency_days')::integer)
    AND (c.inclusion_rules ->> 'min_orders' IS NULL OR r.lifetime_orders >= (c.inclusion_rules ->> 'min_orders')::integer)
    AND (c.inclusion_rules -> 'cities' IS NULL OR cu.city IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'cities')))
    -- exclusion: segments and explicit customers
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))))
    AND NOT (r.customer_id::text IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'customer_ids', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars)   -- per SMS part (0057)
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- Budget: the expected message cost (plus, for a wallet credit, the most that can be
  -- credited: every treated customer) must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost + v_t * coalesce(c.incentive_wallet_amount, 0) > c.budget THEN   -- amount is NULL unless a wallet credit
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget,
      'wallet_exposure', CASE WHEN c.incentive_type = 'wallet_credit' THEN v_t * c.incentive_wallet_amount END);
  END IF;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- The uplift is not taken on trust (review M-04): app.discount_uplift_evidence
  -- returns the uplift this seller's own measured discount campaigns support
  -- (lower 95% bound), or, with no history, the asserted value capped by
  -- unproven_uplift_cap_pp. The asserted value can only lower it.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm_fast(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- GR-06 for a wallet credit (migration 0024). Same evidence rule as a discount
  -- (app.incentive_uplift_evidence over measured wallet campaigns, else the
  -- asserted value capped). Every buyer in the window is assumed to spend the
  -- whole credit, organic buyers included:
  --   Δ_i = p1·AOV·m − p1·credit − p0·AOV·m
  IF c.incentive_type = 'wallet_credit' THEN
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm_fast(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'wallet_credit', c.incentive_wallet_amount,
             'valid_days', c.incentive_valid_days,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_credit_spent', round(sum(p1 * c.incentive_wallet_amount), 0),
             'expected_profit_with_offer', round(sum(p1 * aov * margin), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·m − p1·credit − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * margin) - sum(p1 * c.incentive_wallet_amount) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- Risk (kit formula) + hard triggers (CLAUDE.md GR-07)
  v_risk := round(
      0.35 * least(c.incentive_discount_pct / nullif(s.max_discount_pct, 0), 1) * 100
    + 0.35 * least(v_t::numeric / s.bulk_audience_threshold, 1) * 100
    + 0.30 * CASE WHEN c.is_sensitive THEN 100 ELSE 0 END, 1);
  IF v_risk >= s.high_risk_threshold THEN v_triggers := array_append(v_triggers, 'risk_score'); END IF;
  IF c.incentive_type <> 'none' THEN v_triggers := array_append(v_triggers, 'incentive'); END IF;
  IF v_upl ->> 'source' = 'asserted_unproven' THEN v_triggers := array_append(v_triggers, 'unproven_uplift'); END IF;
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
  -- A deadline backed by a real calendar event still needs a human to confirm it (GR-05/GR-07).
  IF 'deadline' = ANY (v_claims) THEN v_triggers := array_append(v_triggers, 'deadline_claim'); END IF;
  v_needs := cardinality(v_triggers) > 0;

  -- Statistical power (migration 0042): can this audience detect the effect we hope for? Advisory, never a block.
  v_power := app.campaign_power(v_seller, c.id, p_as_of, c.attribution_window_days, c.control_group_pct,
    coalesce(v_upl, app.message_uplift_evidence(v_seller, c.objective, coalesce(s.unproven_message_uplift_pp, 2))));

  v_result := jsonb_build_object(
    'risk_score', v_risk,
    'approval_triggers', to_jsonb(v_triggers),
    'audience', jsonb_build_object('treatment', v_t, 'control', v_c, 'excluded', v_x),
    'expected_message_cost', v_cost,
    'thresholds', jsonb_build_object('high_risk', s.high_risk_threshold, 'large_discount_pct', s.large_discount_pct,
                                     'bulk_audience', s.bulk_audience_threshold, 'max_discount_pct', s.max_discount_pct,
                                     'min_group_size', s.min_group_size),
    'measurable', v_t >= s.min_group_size AND v_c >= s.min_group_size,
    'incentive_estimate', v_est,
    'power', v_power,
    'uplift_targeting', jsonb_build_object('status', v_upl_tgt, 'min_predicted_uplift_pp', c.inclusion_rules -> 'min_predicted_uplift_pp',
                                           'excluded', (SELECT count(*) FROM public.campaign_assignments x
                                                         WHERE x.seller_id = v_seller AND x.campaign_id = c.id AND x.exclusion_reason = 'low_predicted_uplift')),
    'as_of', p_as_of);

  UPDATE public.campaigns
     SET risk = v_result, requires_approval = v_needs, audience_as_of = p_as_of,
         submitted_at = now(), decision_note = NULL, approved_by = NULL, approved_at = NULL,
         status = CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END
   WHERE id = c.id;

  RETURN jsonb_build_object('accepted', true,
                            'status', CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END) || v_result;
END
$function$;
CREATE OR REPLACE FUNCTION app.incentive_estimate(p_seller uuid, p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := p_seller;
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_t      integer;
  v_cost   numeric;
  v_d      numeric;  v_u numeric;
  v_upl    jsonb;
  v_est    jsonb;
  v_delta  numeric;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = p_seller;
  IF NOT FOUND OR c.incentive_type NOT IN ('discount', 'wallet_credit') THEN RETURN NULL; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN
    s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0; s.unproven_uplift_cap_pp := 10;
  END IF;
  SELECT count(*) INTO v_t FROM public.campaign_assignments
   WHERE seller_id = p_seller AND campaign_id = c.id AND group_name = 'treatment';
  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars)   -- per SMS part (0057)
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm_fast(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
  ELSE
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm_fast(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'wallet_credit', c.incentive_wallet_amount,
             'valid_days', c.incentive_valid_days,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_credit_spent', round(sum(p1 * c.incentive_wallet_amount), 0),
             'expected_profit_with_offer', round(sum(p1 * aov * margin), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·m − p1·credit − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * margin) - sum(p1 * c.incentive_wallet_amount) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
  END IF;
  RETURN v_est || jsonb_build_object('expected_delta_net_profit', v_delta, 'as_of', p_as_of);
END
$function$;
CREATE OR REPLACE FUNCTION app.campaign_power(p_seller uuid, p_campaign_id uuid, p_as_of date, p_window integer, p_control_pct numeric, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH aud AS (
    SELECT a.group_name, op.p0
    FROM public.campaign_assignments a
    JOIN public.customer_rfm_fast(p_as_of) r ON r.seller_id = a.seller_id AND r.customer_id = a.customer_id
    CROSS JOIN LATERAL app.organic_p0(p_seller, a.customer_id, p_as_of, p_window, r.ipi_days) op
    WHERE a.seller_id = p_seller AND a.campaign_id = p_campaign_id AND a.group_name IN ('treatment', 'control')
  ), g AS (
    SELECT count(*) FILTER (WHERE group_name = 'treatment')::numeric AS nt,
           count(*) FILTER (WHERE group_name = 'control')::numeric AS nc,
           coalesce(avg(p0), 0) AS p0
    FROM aud
  ), eff AS (
    SELECT CASE
             WHEN p_evidence ->> 'source' = 'measured' THEN
               greatest(0, (p_evidence ->> 'measured_uplift_pp')::numeric - 196 * sqrt(
                 coalesce((p_evidence -> 'treatment' ->> 'conversion_rate')::numeric * (1 - (p_evidence -> 'treatment' ->> 'conversion_rate')::numeric)
                          / nullif((p_evidence -> 'treatment' ->> 'customers')::numeric, 0), 0)
               + coalesce((p_evidence -> 'control' ->> 'conversion_rate')::numeric * (1 - (p_evidence -> 'control' ->> 'conversion_rate')::numeric)
                          / nullif((p_evidence -> 'control' ->> 'customers')::numeric, 0), 0)))
               * least(1, p_window / nullif((p_evidence ->> 'measured_window_days')::numeric, 0))
             ELSE greatest(0, coalesce((p_evidence ->> 'used_uplift_pp')::numeric, 0))
           END / 100 AS d,
           CASE WHEN p_evidence ->> 'source' = 'measured' THEN 'measured_lower_95' ELSE 'assumed' END AS d_source
  ), calc AS (
    SELECT g.*, eff.d, eff.d_source, 2.801585::numeric AS z,
           greatest(least(g.p0, 0.995), 0.005) AS pc,
           greatest(least(g.p0 + eff.d / 2, 0.995), 0.005) AS pbar,
           greatest(least(p_control_pct / 100, 0.95), 0.05) AS cs
    FROM g CROSS JOIN eff
  )
  SELECT jsonb_build_object(
    'treatment', nt::integer, 'control', nc::integer,
    'organic_rate', round(p0, 4),
    'window_days', p_window,
    'mde_pp', CASE WHEN nt > 0 AND nc > 0 THEN round(100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)), 2) END,
    'planning_uplift_pp', round(100 * d, 2),
    'planning_uplift_source', d_source,
    'needed_audience', CASE WHEN d > 0 THEN ceil(z * z * pbar * (1 - pbar) * (1 / (1 - cs) + 1 / cs) / (d * d))::integer END,
    'verdict', CASE WHEN nt = 0 OR nc = 0 THEN 'no_experiment'
                    WHEN d <= 0 THEN 'no_expected_effect'
                    WHEN 100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)) <= 100 * d THEN 'adequate'
                    ELSE 'underpowered' END,
    'rule', 'MDE = 2.8016 * sqrt(p0(1-p0)(1/n_t+1/n_c)) (two-sided 95%, power 80%); needed N for the planning uplift d at this control share')
  FROM calc
$function$;
CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm_fast(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm_fast(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;
CREATE OR REPLACE FUNCTION public.ml_score(p_model_key text, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_spec   jsonb := app.ml_spec(p_model_key);
  v_kind   text;
  v_t0     timestamptz := clock_timestamp();
  m        public.ml_models%ROWTYPE;
  v_n      integer;
  v_psi    numeric;
  v_ms     integer;
BEGIN
  IF v_spec IS NULL THEN RAISE EXCEPTION 'unknown model %', p_model_key USING ERRCODE = '22023'; END IF;
  v_kind := v_spec ->> 'kind';
  SELECT * INTO m FROM public.ml_models WHERE seller_id = v_seller AND model_key = p_model_key AND status = 'champion';
  IF FOUND THEN
    -- 0072: the model's weights, means and spreads unpacked once (not read from JSON for every customer and feature),
    -- each customer's feature vector built once, and only (customer, feature, contribution) sorted
    WITH w AS (
      SELECT n.name, (m.coefficients -> 'weights' ->> n.name)::numeric AS wt, (m.features -> 'mean' ->> n.name)::numeric AS mu,
             nullif((m.features -> 'std' ->> n.name)::numeric, 0) AS sd
      FROM jsonb_array_elements_text(m.features -> 'names') AS n(name)
    ), f AS MATERIALIZED (
      SELECT r.customer_id,
             app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                                   r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric) AS x
      FROM public.customer_rfm_fast(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ), contrib AS (
      SELECT f.customer_id, w.name, w.wt * (((f.x ->> w.name)::numeric - w.mu) / w.sd) AS c
      FROM f CROSS JOIN w
    ), ranked AS (
      -- 0072: the 3 largest contributions per customer in one pass (a lookup into all contributions per customer
      -- grew with customers x customers: 50k customers did not finish in 9 minutes)
      SELECT customer_id, name, c, row_number() OVER (PARTITION BY customer_id ORDER BY abs(c) DESC, name) AS rk FROM contrib
    ), agg AS (
      SELECT customer_id, (m.coefficients ->> 'intercept')::numeric + sum(coalesce(c, 0)) AS z,
             jsonb_agg(jsonb_build_object('feature', name, 'contribution', round(c, 4),
                                          'direction', CASE WHEN c > 0 THEN 'raises' ELSE 'lowers' END) ORDER BY abs(c) DESC, name)
               FILTER (WHERE rk <= 3) AS top
      FROM ranked GROUP BY customer_id
    )
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, m.id, m.version, 'model', a.customer_id, p_as_of, m.horizon_days,
           CASE WHEN v_kind = 'logistic' THEN round(1 / (1 + exp(-greatest(-30, least(30, a.z)))), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN round(greatest(0, (v_spec ->> 'scale')::numeric
                  * (exp(greatest(-30, least(20, a.z))) * coalesce((m.coefficients ->> 'smearing')::numeric, 1) - 1)), 2) END,
           jsonb_build_object('top_contributions', a.top, 'intercept', m.coefficients -> 'intercept', 'model_version', m.version,
                              'scale', CASE WHEN v_kind = 'logistic' THEN 'log-odds' ELSE 'log(1 + profit / 100,000)' END,
                              'validation_auc', m.metrics -> 'validation' -> 'model' -> 'auc',
                              'validation', m.metrics -> 'validation' -> 'model')
    FROM agg a
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    -- PSI of today's scores vs the deciles of the champion's validation scores (10 bins of 10%)
    WITH s AS (SELECT coalesce(probability, predicted_value) AS v FROM public.ml_predictions
                WHERE seller_id = v_seller AND model_key = p_model_key AND as_of = p_as_of AND model_id = m.id),
    e AS (SELECT array_agg(x::numeric ORDER BY o) AS edges FROM jsonb_array_elements_text(m.score_deciles) WITH ORDINALITY AS t(x, o)),
    b AS (SELECT width_bucket(s.v, e.edges) AS bin, count(*)::numeric AS n FROM s, e GROUP BY 1),
    tot AS (SELECT sum(n) AS n FROM b)
    SELECT round(sum((a - 0.1) * ln(a / 0.1)), 4) INTO v_psi
    FROM (SELECT greatest(coalesce(b.n, 0) / nullif(tot.n, 0), 0.0001) AS a FROM generate_series(0, 9) g(bin)
          CROSS JOIN tot LEFT JOIN b ON b.bin = g.bin) z;
  ELSE
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, NULL, 'rule:customer_rfm', 'rule_fallback', r.customer_id, p_as_of, (v_spec ->> 'horizon_days')::integer,
           CASE WHEN v_kind = 'logistic' THEN round(app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric) END,
           jsonb_build_object('reason', 'no champion model (too little data or no model beat the rule)',
                              'rule', v_spec ->> 'rule', 'recency_days', r.recency_days, 'ipi_days', r.ipi_days, 'aov', r.aov,
                              'avg_margin', r.evidence -> 'values' -> 'avg_margin')
    FROM public.customer_rfm_fast(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
  END IF;
  v_ms := round(extract(epoch FROM clock_timestamp() - v_t0) * 1000);
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, duration_ms, rows, psi, drift_flag, detail)
  VALUES (v_seller, p_model_key, 'score', p_as_of, m.id, v_ms, v_n, v_psi, coalesce(v_psi >= 0.2, false),
          jsonb_build_object('source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END, 'model_version', m.version,
                             'psi_rule', 'PSI = Σ (a − e)·ln(a/e) over the deciles of the champion''s validation scores; ≥ 0.2 = drift'));
  RETURN jsonb_build_object('model_key', p_model_key, 'as_of', p_as_of, 'scored', v_n,
                            'source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END,
                            'model_version', m.version, 'duration_ms', v_ms, 'psi', v_psi, 'drift', coalesce(v_psi >= 0.2, false));
END
$function$;
CREATE OR REPLACE FUNCTION app.referral_ineligibility(p_seller uuid, p_customer uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH p AS (SELECT * FROM public.referral_programs WHERE seller_id = p_seller),
  c AS (SELECT * FROM public.customers WHERE seller_id = p_seller AND id = p_customer),
  o AS (SELECT count(*) AS n FROM public.v_valid_invoices WHERE seller_id = p_seller AND customer_id = p_customer
          AND status = 'completed' AND purchased_at < app.day_start(p_as_of)),
  s AS (SELECT satisfaction_score FROM public.customer_rfm_one(p_as_of, p_customer))   -- 0074: one customer, not all
  SELECT coalesce(jsonb_agg(x) FILTER (WHERE x IS NOT NULL), '[]'::jsonb) FROM (
    SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM c) THEN 'customer_not_found' END AS x
    UNION ALL SELECT CASE WHEN (SELECT erased_at FROM c) IS NOT NULL THEN 'erased' END
    UNION ALL SELECT CASE WHEN (SELECT n FROM o) < coalesce((SELECT min_referrer_orders FROM p), 2) THEN 'too_few_orders' END
    UNION ALL SELECT CASE WHEN coalesce((SELECT satisfaction_score FROM s), 0) < coalesce((SELECT min_satisfaction FROM p), 70) THEN 'satisfaction_below_threshold' END
    UNION ALL SELECT CASE WHEN EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = p_seller AND e.customer_id = p_customer
                AND e.event_type = 'complained' AND e.occurred_at > app.day_start(p_as_of) - interval '90 days'
                AND coalesce((e.metadata ->> 'resolved')::boolean, false) = false) THEN 'unresolved_complaint' END
    UNION ALL SELECT CASE WHEN NOT coalesce((SELECT consent_sms FROM c), false) OR coalesce((SELECT archived_for_marketing FROM c), true)
                THEN 'opted_out_or_no_consent' END
    UNION ALL SELECT CASE WHEN EXISTS (SELECT 1 FROM public.referral_logs r WHERE r.seller_id = p_seller AND r.referrer_id = p_customer
                AND r.fraud_score >= coalesce((SELECT fraud_block_score FROM p), 80)) THEN 'fraud_flag' END
  ) z
$function$;

-- +migrate Down

CREATE OR REPLACE FUNCTION app.fisher_greater(p_a integer, p_na integer, p_nb integer, p_n integer)
 RETURNS double precision
 LANGUAGE sql
 IMMUTABLE STRICT
 SET search_path TO ''
AS $function$
  -- 0072: a term below e^-700 adds nothing to a probability, but exp() of it raises "underflow" with large counts
  -- (a store with 300k invoices: suggestions, /today and /basket failed); such terms are left out
  SELECT least(1, coalesce(sum(exp(t.lp)) FILTER (WHERE t.lp > -700), 0))
  FROM generate_series(greatest(p_a, p_nb - (p_n - p_na), 0), least(p_na, p_nb)) x,
       LATERAL (SELECT (app.ln_gamma(p_na + 1) - app.ln_gamma(x + 1) - app.ln_gamma(p_na - x + 1))
                     + (app.ln_gamma(p_n - p_na + 1) - app.ln_gamma(p_nb - x + 1) - app.ln_gamma(p_n - p_na - p_nb + x + 1))
                     - (app.ln_gamma(p_n + 1) - app.ln_gamma(p_nb + 1) - app.ln_gamma(p_n - p_nb + 1)) AS lp) t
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
    SELECT s.win, s.n, s.m, b.m AS bm, s.m - b.m AS d, sqrt(s.v / s.n + b.v / b.n) AS se,
           -- Welch-Satterthwaite df; two-sided 95%, Bonferroni over the three lead weeks (z 2.394) or 1.96 for the event itself
           app.t_crit(CASE WHEN s.win LIKE 'week_%' THEN 2.393980 ELSE 1.959964 END,
                      CASE WHEN s.v / s.n + b.v / b.n > 0
                           THEN (s.v / s.n + b.v / b.n) ^ 2 / ((s.v / s.n) ^ 2 / greatest(s.n - 1, 1) + (b.v / b.n) ^ 2 / greatest(b.n - 1, 1)) END) AS t
    FROM st s CROSS JOIN st b WHERE b.win = 'baseline' AND s.win <> 'baseline'
  ), hist AS (
    -- a seller who only started selling inside the window has an empty baseline, not a quiet one
    SELECT EXISTS (SELECT 1 FROM public.v_valid_invoices i WHERE i.seller_id = (SELECT app.require_seller()) AND i.status = 'completed'
                    AND i.purchased_at < app.day_start(p_last_date - 49)) AS ok
  ), lead AS (
    SELECT win FROM cmp, hist WHERE hist.ok AND win LIKE 'week_%' AND d - t * se > 0 ORDER BY win DESC LIMIT 1
  )
  SELECT jsonb_build_object(
    'last_occasion', p_last_date,
    'baseline_daily_revenue', round((SELECT m FROM st WHERE win = 'baseline'), 0),
    'windows', (SELECT jsonb_object_agg(win, jsonb_build_object('daily_revenue', round(m, 0), 'change_pct', CASE WHEN bm > 0 THEN round(100 * d / bm, 1) END,
                                        'significant', (SELECT ok FROM hist) AND d - t * se > 0)) FROM cmp),
    'history_before_window', (SELECT ok FROM hist),
    'suggested_start_days_before', CASE (SELECT win FROM lead) WHEN 'week_3' THEN 21 WHEN 'week_2' THEN 14 WHEN 'week_1' THEN 7 END,
    'had_sales', (SELECT sum(r) FROM rev) > 0,
    'rule', 'earliest week before last year''s occasion whose daily revenue was above the 4-week baseline (Welch t, 95%, Bonferroni over 3 weeks); needs sales before the window')
$function$;
CREATE OR REPLACE FUNCTION public.sales_summary(p_as_of date DEFAULT CURRENT_DATE, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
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
CREATE OR REPLACE FUNCTION public.seasonal_profile(p_as_of date)
 RETURNS TABLE(category_id uuid, category_name text, season text, units numeric, revenue numeric, covered_days integer, occurrences integer, units_per_day numeric, season_index numeric, declared_season text, confidence text)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH sales AS (
    SELECT p.category_id, (i.purchased_at AT TIME ZONE app.business_tz())::date AS day, it.quantity,
           it.quantity * it.unit_price - it.discount_amount AS revenue
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    JOIN public.products p ON p.seller_id = it.seller_id AND p.id = it.product_id
    WHERE i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of) AND p.category_id IS NOT NULL
  ), span AS (
    SELECT min(day) AS first_day FROM sales
  ), days AS (
    SELECT d::date AS day, app.persian_season(d::date) AS season,
           -- a season occurrence = the solar year it starts in (winter spans two Gregorian years)
           extract(year FROM d::date - 79)::integer AS solar_year
    FROM span CROSS JOIN LATERAL generate_series(span.first_day, p_as_of - 1, interval '1 day') d
  ), cover AS (
    -- an occurrence needs at least 30 covered days of that season in that solar year
    SELECT season, sum(n)::integer AS covered_days, count(*) FILTER (WHERE n >= 30)::integer AS occurrences
    FROM (SELECT season, solar_year, count(*) AS n FROM days GROUP BY 1, 2) y GROUP BY 1
  ), cats AS (
    SELECT c.id, c.name,
           (SELECT mode() WITHIN GROUP (ORDER BY pr.season) FROM public.products pr WHERE pr.seller_id = c.seller_id AND pr.category_id = c.id AND pr.season IS NOT NULL) AS declared
    FROM public.product_categories c WHERE EXISTS (SELECT 1 FROM sales s WHERE s.category_id = c.id)
  ), per AS (
    SELECT ca.id, ca.name, cv.season, cv.covered_days, cv.occurrences, ca.declared,
           coalesce(sum(s.quantity), 0)::numeric AS units, coalesce(sum(s.revenue), 0) AS revenue
    FROM cats ca CROSS JOIN cover cv
    LEFT JOIN sales s ON s.category_id = ca.id AND app.persian_season(s.day) = cv.season
    GROUP BY ca.id, ca.name, cv.season, cv.covered_days, cv.occurrences, ca.declared
  )
  SELECT id, name, season, units, revenue, covered_days, occurrences,
         round(units / nullif(covered_days, 0), 4),
         round((units / nullif(covered_days, 0)) / nullif(sum(units) OVER (PARTITION BY id) / nullif(sum(covered_days) OVER (PARTITION BY id), 0), 0), 3),
         declared,
         CASE WHEN covered_days < 45 THEN 'insufficient' WHEN occurrences < 2 THEN 'low' ELSE 'medium' END
  FROM per ORDER BY name, CASE season WHEN 'spring' THEN 1 WHEN 'summer' THEN 2 WHEN 'autumn' THEN 3 ELSE 4 END
$function$;
CREATE OR REPLACE FUNCTION public.price_sensitivity(p_as_of date)
 RETURNS TABLE(seller_id uuid, customer_id uuid, orders integer, score numeric, band text, components jsonb, recommended_incentives text[], evidence jsonb)
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH cfg AS (
    SELECT coalesce(a.price_sensitivity_min_orders, 3) AS min_orders,
           coalesce(a.price_sensitivity_high, 60) AS hi, coalesce(a.price_sensitivity_low, 30) AS lo,
           coalesce(m.max_discount_pct, 30) AS max_disc
    FROM (SELECT app.current_seller_id() AS sid) s
    LEFT JOIN public.analytics_settings a ON a.seller_id = s.sid
    LEFT JOIN public.messaging_settings m ON m.seller_id = s.sid
  ), inv AS (
    SELECT i.seller_id, i.customer_id, count(*) AS orders,
           count(*) FILTER (WHERE i.discount_amount > 0) AS discounted,
           avg(i.discount_amount / nullif(i.subtotal, 0)) FILTER (WHERE i.discount_amount > 0) AS depth
    FROM public.v_valid_invoices i
    WHERE i.status = 'completed' AND i.customer_id IS NOT NULL AND i.purchased_at < app.day_start(p_as_of)
    GROUP BY i.seller_id, i.customer_id
  ), wal AS (
    SELECT a.customer_id, sum(t.amount) AS credited,
           sum(t.amount - t.remaining_amount) - coalesce(sum(x.expired_or_reversed), 0) AS spent
    FROM public.wallet_accounts a
    JOIN public.wallet_transactions t ON t.seller_id = a.seller_id AND t.wallet_account_id = a.id AND t.transaction_type = 'credit'
                                     AND t.created_at < app.day_start(p_as_of)
    LEFT JOIN LATERAL (
      SELECT sum(al.amount) AS expired_or_reversed
      FROM public.wallet_allocations al JOIN public.wallet_transactions o ON o.id = al.transaction_id
      WHERE al.credit_transaction_id = t.id AND (o.transaction_type = 'expire' OR (o.transaction_type = 'reversal' AND o.direction = -1))
    ) x ON true
    GROUP BY a.customer_id
  ), sig AS (
    SELECT inv.*, cfg.*,
           inv.discounted::numeric / inv.orders AS d_ratio,
           least(1, coalesce(inv.depth, 0) / nullif(cfg.max_disc / 100, 0)) AS d_depth,
           CASE WHEN wal.credited > 0 THEN least(1, greatest(0, wal.spent / wal.credited)) END AS w_react,
           wal.credited, wal.spent
    FROM inv CROSS JOIN cfg LEFT JOIN wal ON wal.customer_id = inv.customer_id
  ), scored AS (
    SELECT sig.*,
      CASE WHEN sig.orders >= sig.min_orders THEN round(100 *
        (0.45 * sig.d_ratio + 0.35 * sig.d_depth + coalesce(0.20 * sig.w_react, 0))
        / (0.80 + CASE WHEN sig.w_react IS NULL THEN 0 ELSE 0.20 END), 1) END AS s
    FROM sig
  )
  SELECT sc.seller_id, sc.customer_id, sc.orders::integer, sc.s,
    CASE WHEN sc.s IS NULL THEN 'unknown' WHEN sc.s >= sc.hi THEN 'high' WHEN sc.s < sc.lo THEN 'low' ELSE 'medium' END,
    jsonb_build_object(
      'discount_ratio', round(sc.d_ratio, 4), 'full_price_ratio', round(1 - sc.d_ratio, 4),
      'discount_depth_pct', round(coalesce(sc.depth, 0) * 100, 2), 'discount_depth_score', round(sc.d_depth, 4),
      'wallet_reaction', round(sc.w_react, 4),
      'free_shipping_reaction', NULL, 'bundle_reaction', NULL),
    CASE WHEN sc.s IS NULL THEN ARRAY[]::text[]
         WHEN sc.s >= sc.hi THEN ARRAY['discount', 'wallet_credit', 'real_deadline']
         WHEN sc.s < sc.lo THEN ARRAY['exclusivity', 'vip_service', 'new_product_notice', 'gift_wrap']
         ELSE ARRAY['bundle', 'free_shipping', 'service_perk'] END,
    jsonb_build_object(
      'orders', sc.orders, 'discounted_orders', sc.discounted, 'min_orders', sc.min_orders,
      'wallet_credited', sc.credited, 'wallet_spent', sc.spent, 'max_discount_pct', sc.max_disc,
      'weights', jsonb_build_object('discount_ratio', 0.45, 'discount_depth', 0.35, 'wallet_reaction', 0.20),
      'bands', jsonb_build_object('high_from', sc.hi, 'low_below', sc.lo),
      'unavailable', jsonb_build_object('free_shipping_reaction', 'no free-shipping offers are recorded yet',
                                        'bundle_reaction', 'no bundle offers are recorded yet'),
      'reason', CASE WHEN sc.s IS NULL THEN 'insufficient_history' END,
      'formula', '100 x Σ w·signal / Σ w over available signals')
  FROM scored sc
$function$;
CREATE OR REPLACE FUNCTION public.kpi_summary(p_as_of date, p_days integer DEFAULT 30)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.current_seller_id();
  v_end    timestamptz := app.day_start(p_as_of);
  v_start  timestamptz := app.day_start(p_as_of - p_days);
  v_pstart timestamptz := app.day_start(p_as_of - 2 * p_days);
  -- system activity (messages, suggestions, jobs) is real time: the last `days` days up to now
  v_astart timestamptz := now() - make_interval(days => p_days);
  v_aend   timestamptz := now();
  c record;  s record;  p record;  i record;  g record;  o record;  m record;  q record;  u record;
  v_prev_dead numeric;  v_prev_seg jsonb;  v_drift numeric;  rf record;
BEGIN
  IF v_seller IS NULL THEN RAISE EXCEPTION 'no seller in the session' USING ERRCODE = '42501'; END IF;
  IF p_as_of IS NULL OR p_days IS NULL OR p_days NOT BETWEEN 1 AND 366 THEN
    RAISE EXCEPTION 'as_of is required and days must be 1..366' USING ERRCODE = '22023';
  END IF;

  -- ---- customer -----------------------------------------------------------
  WITH done AS (
    SELECT customer_id, purchased_at FROM public.v_valid_invoices
     WHERE status = 'completed' AND customer_id IS NOT NULL AND purchased_at < v_end
  ), life AS (SELECT customer_id, count(*) AS n, min(purchased_at) AS first_at FROM done GROUP BY customer_id),
  cur AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_start),
  prev AS (SELECT DISTINCT customer_id FROM done WHERE purchased_at >= v_pstart AND purchased_at < v_start)
  SELECT (SELECT count(*) FROM life) AS buyers_life,
         (SELECT count(*) FROM life WHERE n >= 2) AS repeaters_life,
         (SELECT count(*) FROM cur) AS buyers_cur,
         (SELECT count(*) FROM cur JOIN life USING (customer_id) WHERE life.first_at < v_start) AS returning_cur,
         (SELECT count(*) FROM prev) AS buyers_prev,
         (SELECT count(*) FROM prev JOIN cur USING (customer_id)) AS retained
    INTO c;
  SELECT count(*) AS customers,
         count(*) FILTER (WHERE segment = 'Churned') AS churned,
         count(*) FILTER (WHERE segment = 'VIP') AS vip,
         count(*) FILTER (WHERE segment = 'VIP' AND recency_days <= p_days) AS vip_active,
         round(avg(x.ipi_days) FILTER (WHERE NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)), 1) AS avg_ipi, round(avg(clv), 0) AS avg_clv, round(avg(satisfaction_score), 1) AS avg_sat,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND NOT coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted,
         count(*) FILTER (WHERE x.expected_next_purchase IS NOT NULL AND coalesce((x.evidence #>> '{values,ipi_is_seller_median_fallback}')::boolean, false)) AS predicted_fallback,
         (SELECT jsonb_object_agg(segment, n) FROM (SELECT segment, count(*) AS n FROM public.customer_rfm(p_as_of) GROUP BY segment) z) AS seg
    INTO s
    FROM public.customer_rfm(p_as_of) x;
  SELECT count(*) FILTER (WHERE e.source = 'opt_out_link') AS opt_outs INTO q
    FROM public.consent_events e WHERE e.created_at >= v_astart AND e.created_at < v_aend;
  SELECT count(*) FILTER (WHERE l.sent_at >= v_astart AND l.sent_at < v_aend) AS sent,
         count(*) FILTER (WHERE l.delivered_at >= v_astart AND l.delivered_at < v_aend) AS delivered,
         count(*) FILTER (WHERE l.failed_at >= v_astart AND l.failed_at < v_aend) AS failed,
         count(*) FILTER (WHERE l.clicked_at >= v_astart AND l.clicked_at < v_aend) AS clicked,
         coalesce(sum(CASE WHEN l.sent_at >= v_astart AND l.sent_at < v_aend THEN
           CASE cp.channel WHEN 'sms' THEN ms.cost_per_message_sms * app.sms_parts(cp.message, ms.sms_footer_chars) WHEN 'email' THEN ms.cost_per_message_email ELSE ms.cost_per_message_push END END), 0) AS msg_cost
    INTO m
    FROM public.campaign_logs l JOIN public.campaigns cp ON cp.seller_id = l.seller_id AND cp.id = l.campaign_id
    LEFT JOIN public.messaging_settings ms ON ms.seller_id = l.seller_id;

  -- ---- sales and profit ------------------------------------------------------
  WITH cur AS (
    SELECT * FROM public.v_valid_invoices WHERE status = 'completed' AND purchased_at >= v_start AND purchased_at < v_end
  ), lines AS (
    SELECT it.invoice_id, it.quantity, p2.category_id,
           it.quantity * it.unit_price - coalesce(it.discount_amount, 0) AS line_revenue,
           it.quantity * coalesce(it.cost_price, 0) AS line_cost
    FROM public.invoice_items it JOIN cur ON cur.id = it.invoice_id
    LEFT JOIN public.products p2 ON p2.seller_id = it.seller_id AND p2.id = it.product_id
  )
  SELECT (SELECT count(*) FROM cur) AS orders,
         (SELECT coalesce(sum(total_amount), 0) FROM cur) AS revenue,
         (SELECT coalesce(sum(net_profit), 0) FROM cur) AS net_profit,
         (SELECT coalesce(sum(discount_amount), 0) FROM cur) AS discount_cost,
         (SELECT coalesce(sum(wallet_amount), 0) FROM cur) AS wallet_cost,
         (SELECT count(DISTINCT customer_id) FROM cur) AS buyers,
         (SELECT coalesce(sum(quantity), 0) FROM lines) AS units,
         (SELECT coalesce(sum(line_revenue), 0) FROM lines) AS line_revenue,
         (SELECT coalesce(sum(line_cost), 0) FROM lines) AS line_cost,
         (SELECT count(*) FROM (SELECT invoice_id FROM lines GROUP BY invoice_id HAVING count(DISTINCT category_id) >= 2) z) AS multi_category
    INTO p;
  SELECT count(*) AS measured,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'customers')::numeric), 0) AS n_t,
         coalesce(sum((o2.evidence -> 'treatment' ->> 'converters')::numeric), 0) AS x_t,
         coalesce(sum((o2.evidence ->> 'delta_net_profit')::numeric), 0) AS delta,
         coalesce(sum((o2.evidence ->> 'message_cost')::numeric + coalesce((o2.evidence ->> 'wallet_cost')::numeric, 0)), 0) AS cost,
         coalesce(sum(CASE WHEN (o2.evidence -> 'treatment' ->> 'customers')::numeric > 0 AND (o2.evidence -> 'control' ->> 'customers')::numeric > 0
           THEN (o2.evidence -> 'treatment' ->> 'customers')::numeric
                * ((o2.evidence -> 'treatment' ->> 'revenue')::numeric / (o2.evidence -> 'treatment' ->> 'customers')::numeric
                   - (o2.evidence -> 'control' ->> 'revenue')::numeric / (o2.evidence -> 'control' ->> 'customers')::numeric) END), 0) AS incr_revenue
    INTO g
    FROM public.action_outcome_logs o2
   WHERE o2.action_type = 'campaign' AND o2.outcome IN ('positive', 'not_positive')
     -- campaigns whose attribution window ended inside the period
     AND (o2.evidence -> 'window' ->> 'to')::timestamptz >= v_start AND (o2.evidence -> 'window' ->> 'to')::timestamptz < v_end;

  -- ---- inventory ---------------------------------------------------------------
  SELECT count(*) FILTER (WHERE x.is_dead_stock) AS dead,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric) FILTER (WHERE x.is_dead_stock), 0) AS dead_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric), 0) AS stock_value,
         coalesce(sum((x.evidence -> 'values' ->> 'stock_value')::numeric)
           FILTER (WHERE NOT x.is_dead_stock AND (x.is_low_velocity OR x.days_of_cover > 90)), 0) AS at_risk_value,
         count(*) AS products,
         count(*) FILTER (WHERE x.on_hand <= 0) AS stocked_out,
         round(avg(x.velocity), 4) AS avg_velocity
    INTO i
    FROM public.inventory_intelligence(p_as_of) x JOIN public.products pr ON pr.seller_id = x.seller_id AND pr.id = x.product_id
   WHERE pr.is_active;
  SELECT sum(im.on_hand * coalesce(pr.cost_price, 0)) INTO v_prev_dead
    FROM public.inventory_metrics_daily im JOIN public.products pr ON pr.seller_id = im.seller_id AND pr.id = im.product_id
   WHERE im.as_of = p_as_of - p_days AND im.is_dead_stock;
  SELECT jsonb_object_agg(segment, n) INTO v_prev_seg
    FROM (SELECT segment, count(*) AS n FROM public.customer_metrics_daily WHERE as_of = p_as_of - p_days GROUP BY segment) z;
  IF v_prev_seg IS NOT NULL AND s.customers > 0 THEN
    SELECT round(0.5 * sum(abs(coalesce((s.seg ->> k)::numeric, 0) / s.customers
                               - coalesce((v_prev_seg ->> k)::numeric, 0) / nullif((SELECT sum(value::numeric) FROM jsonb_each_text(v_prev_seg)), 0))), 4)
      INTO v_drift
      FROM (SELECT jsonb_object_keys(s.seg) AS k UNION SELECT jsonb_object_keys(v_prev_seg)) keys;
  END IF;

  -- ---- suggestions and operations ------------------------------------------
  SELECT count(*) FILTER (WHERE ss.created_at >= v_astart AND ss.created_at < v_aend AND ss.suggestion_type <> 'no_action') AS shown,
         count(*) FILTER (WHERE ss.executed_at >= v_astart AND ss.executed_at < v_aend) AS executed,
         count(*) FILTER (WHERE ss.status = 'cancelled' AND ss.updated_at >= v_astart AND ss.updated_at < v_aend
                          AND (ss.decision_note LIKE 'campaign rejected%' OR ss.decision_note LIKE 'not sent%')) AS blocked
    INTO o
    FROM public.smart_suggestions ss;
  SELECT count(*) FILTER (WHERE ol.outcome_status IS NOT NULL AND ol.outcome <> 'held_out') AS judged,
         count(*) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out') AS converted,
         coalesce(sum(ol.actual_net_profit) FILTER (WHERE ol.actual_purchase AND ol.outcome <> 'held_out'), 0) AS profit
    INTO u
    FROM public.action_outcome_logs ol
   WHERE ol.action_type = 'suggestion' AND ol.measured_at >= v_astart AND ol.measured_at < v_aend;   -- outcomes recorded in the period

  -- ---- referral (PDF §18; alias vi, not i: i is the inventory record) -----------------------------------------------
  SELECT (SELECT count(*) FROM public.smart_suggestions WHERE suggestion_type = 'referral_invite' AND created_at >= v_astart AND created_at <= v_aend) AS invites,
         count(*) FILTER (WHERE rl.status <> 'rejected') AS registrations,
         count(*) FILTER (WHERE rl.status IN ('qualified', 'rewarded')) AS converted,
         count(*) FILTER (WHERE rl.fraud_score >= coalesce((SELECT fraud_review_score FROM public.referral_programs), 40)) AS suspicious,
         count(*) AS all_referrals,
         coalesce(sum(rl.reward_for_referee), 0) + coalesce(sum(rl.reward_for_referrer) FILTER (WHERE rl.status = 'rewarded'), 0) AS reward_cost,
         (SELECT count(*) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_orders,
         (SELECT coalesce(sum(vi.net_profit), 0) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_profit,
         (SELECT count(DISTINCT vi.customer_id) FROM public.v_valid_invoices vi JOIN public.customers cu ON cu.id = vi.customer_id
           WHERE cu.referred_by_customer_id IS NOT NULL AND vi.status = 'completed' AND vi.purchased_at >= v_start AND vi.purchased_at < v_end) AS referred_buyers
    INTO rf
    FROM public.referral_logs rl WHERE rl.created_at >= v_astart AND rl.created_at <= v_aend;

  RETURN jsonb_build_object(
    'as_of', p_as_of, 'days', p_days,
    'period', jsonb_build_object('from', v_start, 'to', v_end, 'applies_to', 'customer, sales, profit, inventory'),
    'activity_period', jsonb_build_object('from', v_astart, 'to', v_aend,
      'applies_to', 'messages (unsubscribe, delivery, CTR, communication cost), suggestions, jobs: real-time activity'),
    'source', 'v_valid_invoices (GR-08): cancelled, fraudulent and invalid invoices excluded; net profit after discount and wallet cost',
    'customer', jsonb_build_object(
      'second_purchase_rate', app.kpi(app.ratio(c.repeaters_life, c.buyers_life), 'ratio', 'customers with 2+ completed orders / customers with 1+',
                                      jsonb_build_object('repeaters', c.repeaters_life, 'buyers', c.buyers_life)),
      'repeat_purchase_rate', app.kpi(app.ratio(c.returning_cur, c.buyers_cur), 'ratio', 'buyers in the period who had bought before it / buyers in the period',
                                      jsonb_build_object('returning', c.returning_cur, 'buyers', c.buyers_cur)),
      'retention_rate', app.kpi(app.ratio(c.retained, c.buyers_prev), 'ratio', 'buyers of the previous period who bought again in this period',
                                jsonb_build_object('retained', c.retained, 'previous_buyers', c.buyers_prev)),
      'churn_rate', app.kpi(app.ratio(s.churned, s.customers), 'ratio', 'share of customers in the Churned RFM segment',
                            jsonb_build_object('churned', s.churned, 'customers', s.customers)),
      'vip_retention', app.kpi(app.ratio(s.vip_active, s.vip), 'ratio', 'VIP customers who bought within the period',
                               jsonb_build_object('active_vip', s.vip_active, 'vip', s.vip)),
      'avg_interpurchase_days', app.kpi(s.avg_ipi, 'days', 'mean IPI over customers with 2+ purchases'),
      'avg_clv', app.kpi(s.avg_clv, 'toman', 'mean explainable CLV (AOV x 365/IPI x margin x expected life)'),
      'satisfaction', app.kpi(s.avg_sat, 'score_0_100', 'mean rule-based satisfaction score (1 - return rate, campaign reaction)'),
      'unsubscribe_rate', app.kpi(app.ratio(q.opt_outs, m.sent), 'ratio', 'opt-out-link withdrawals / messages sent in the period',
                                  jsonb_build_object('opt_outs', q.opt_outs, 'sent', m.sent))),
    'sales', jsonb_build_object(
      'revenue', app.kpi(p.revenue, 'toman', 'total of completed valid invoices in the period', jsonb_build_object('orders', p.orders)),
      'aov', app.kpi(app.ratio(p.revenue, p.orders, 0), 'toman', 'revenue / orders'),
      'basket_size', app.kpi(app.ratio(p.units, p.orders, 2), 'items', 'units per completed order', jsonb_build_object('units', p.units)),
      'cross_sell_rate', app.kpi(app.ratio(p.multi_category, p.orders), 'ratio', 'orders with items from 2+ categories / orders',
                                 jsonb_build_object('multi_category_orders', p.multi_category)),
      'campaign_conversion_rate', app.kpi(app.ratio(g.x_t, g.n_t), 'ratio', 'treatment converters / treatment customers of campaigns measured in the period',
                                          jsonb_build_object('measured_campaigns', g.measured, 'converters', g.x_t, 'treatment', g.n_t)),
      'campaign_incremental_revenue', app.kpi(CASE WHEN g.measured > 0 THEN round(g.incr_revenue, 0) END, 'toman',
                                              'Σ n_t·(mean revenue treatment − mean revenue control); organic purchases not credited'),
      'upsell_rate', app.kpi_na('orders of a higher-priced item after an upsell offer', 'upsell offers are not tracked yet'),
      'bundle_take_up', (SELECT CASE WHEN count(*) = 0 OR sum(bp.a_orders_after) = 0
                                      THEN app.kpi_na('orders with both products of an approved bundle / orders with its first product, since approval', 'no approved bundle with orders yet')
                                      ELSE app.kpi(round(sum(bp.both_after)::numeric / sum(bp.a_orders_after), 4), 'ratio',
                                                   'orders with both products of an approved bundle / orders with its first product, since approval (pre/post, not incremental)',
                                                   jsonb_build_object('bundles', count(*), 'a_orders', sum(bp.a_orders_after), 'both', sum(bp.both_after),
                                                                      'rate_before', round(sum(bp.both_before)::numeric / nullif(sum(bp.a_orders_before), 0), 4))) END
                           FROM public.bundle_performance(p_as_of) bp)),
    'profit', jsonb_build_object(
      'gross_margin', app.kpi(app.ratio(p.line_revenue - p.line_cost, p.line_revenue), 'ratio', '(line revenue − cost of goods) / line revenue',
                              jsonb_build_object('line_revenue', p.line_revenue, 'cost_of_goods', p.line_cost)),
      'net_profit', app.kpi(p.net_profit, 'toman', 'Σ net profit of completed valid invoices (after discount and wallet cost)'),
      'profit_per_customer', app.kpi(app.ratio(p.net_profit, p.buyers, 0), 'toman', 'net profit / buyers in the period', jsonb_build_object('buyers', p.buyers)),
      'campaign_roi', app.kpi(CASE WHEN g.measured > 0 THEN app.ratio(g.delta, g.cost, 2) END, 'ratio',
                              'Σ incremental net profit / Σ (message + wallet cost) of campaigns measured in the period',
                              jsonb_build_object('delta_net_profit', g.delta, 'cost', g.cost, 'measured_campaigns', g.measured)),
      'discount_cost', app.kpi(p.discount_cost, 'toman', 'Σ invoice discounts in the period'),
      'wallet_cost', app.kpi(p.wallet_cost, 'toman', 'Σ wallet money spent on invoices in the period'),
      'communication_cost', app.kpi(m.msg_cost, 'toman', 'messages sent in the period x cost per message of their channel', jsonb_build_object('sent', m.sent)),
      'cac', app.kpi_na('acquisition spend / new customers', 'no acquisition spend is recorded'),
      'referral_roi', app.kpi(app.ratio(rf.referred_profit, rf.reward_cost, 2), 'ratio',
                              'net profit of referred customers in the period / referral rewards granted (not incremental)',
                              jsonb_build_object('referred_profit', rf.referred_profit, 'reward_cost', rf.reward_cost))),
    'referral', jsonb_build_object(
      'invitations', app.kpi(rf.invites, 'count', 'owner-approved referral invitations created'),
      'registrations', app.kpi(rf.registrations, 'count', 'referred customers registered (rejected excluded)'),
      'referred_orders', app.kpi(rf.referred_orders, 'count', 'completed valid orders of referred customers in the sales period'),
      'conversion', app.kpi(app.ratio(rf.converted, rf.registrations), 'ratio', 'registrations whose first qualifying order arrived'),
      'reward_cost', app.kpi(rf.reward_cost, 'toman', 'referee credits + released referrer rewards'),
      'fraud_rate', app.kpi(app.ratio(rf.suspicious, rf.all_referrals), 'ratio', 'referrals at or above the review fraud score'),
      'net_profit_per_referred_customer', app.kpi(app.ratio(rf.referred_profit, rf.referred_buyers, 0), 'toman',
                                                  'net profit of referred customers / referred buyers in the sales period')),
    'inventory', jsonb_build_object(
      'dead_stock_value', app.kpi(i.dead_value, 'toman', 'on hand x unit cost of dead-stock products', jsonb_build_object('dead_products', i.dead)),
      'dead_stock_change', CASE WHEN v_prev_dead IS NULL THEN app.kpi_na('dead-stock value now − at the start of the period', 'no nightly snapshot for the start of the period')
                                ELSE app.kpi(i.dead_value - v_prev_dead, 'toman', 'dead-stock value now − at the start of the period (current unit cost); negative = reduced',
                                             jsonb_build_object('start_value', v_prev_dead)) END,
      'inventory_turnover', app.kpi(app.ratio(p.line_cost, i.stock_value, 2), 'ratio', 'cost of goods sold in the period / current stock value',
                                    jsonb_build_object('stock_value', i.stock_value)),
      'avg_velocity', app.kpi(i.avg_velocity, 'units_per_day', 'mean units sold per day over active products'),
      'stockout_rate', app.kpi(app.ratio(i.stocked_out, i.products), 'ratio', 'active products with nothing on hand / active products',
                               jsonb_build_object('stocked_out', i.stocked_out, 'products', i.products)),
      'at_risk_stock_value', app.kpi(i.at_risk_value, 'toman', 'stock value of low-velocity or >90 days-of-cover products (not yet dead)'),
      'restock_accuracy', app.kpi_na('restock alerts followed by sales within cover', 'needs a history of restock decisions'),
      'forecast_error', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('mean |predicted churn probability − actual churn| of the latest evaluated predictions', 'no stored prediction is old enough to evaluate yet')
                                     ELSE app.kpi((x.detail ->> 'mae')::numeric, 'ratio', 'mean |predicted churn probability − actual churn| of the latest evaluated predictions',
                                                  x.detail || jsonb_build_object('evaluated', x.rows)) END
                           FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'evaluate'
                                                            ORDER BY created_at DESC LIMIT 1) x ON true)),
    'suggestions', jsonb_build_object(
      'shown', app.kpi(o.shown, 'count', 'suggestions created in the period (no-action excluded)'),
      'executed', app.kpi(o.executed, 'count', 'suggestions executed in the period'),
      'ctr', app.kpi(app.ratio(m.clicked, m.delivered), 'ratio', 'clicked / delivered messages in the period'),
      'conversion', app.kpi(app.ratio(u.converted, u.judged), 'ratio', 'treated suggestions followed by a purchase within 7 days / treated suggestions with an outcome',
                            jsonb_build_object('converted', u.converted, 'judged', u.judged)),
      'suggestion_profit', app.kpi(u.profit, 'toman', 'Σ net profit of purchases after treated suggestions (not incremental; see campaign results for lift)'),
      'rule_quality', (SELECT app.kpi(round(avg(r.lift), 2), 'lift', 'mean lift of active basket rules',
                                      jsonb_build_object('rules', count(*), 'avg_support', round(avg(r.support), 4), 'avg_confidence', round(avg(r.confidence), 4)))
                         FROM public.market_basket_rules(p_as_of) r WHERE r.is_active)),
    'operational', jsonb_build_object(
      'action_success_rate', app.kpi(app.ratio(o.executed, o.executed + o.blocked), 'ratio', 'executed / (executed + stopped by the campaign gates) suggestions',
                                     jsonb_build_object('executed', o.executed, 'blocked', o.blocked)),
      'delivery_rate', app.kpi(app.ratio(m.delivered, m.sent), 'ratio', 'delivered / sent messages in the period',
                               jsonb_build_object('delivered', m.delivered, 'sent', m.sent, 'failed', m.failed)),
      'job_failure_rate', (SELECT app.kpi(app.ratio(count(*) FILTER (WHERE status = 'failed'), count(*)), 'ratio', 'failed / all job runs started in the period',
                                          jsonb_build_object('runs', count(*), 'failed', count(*) FILTER (WHERE status = 'failed')))
                             FROM public.job_runs WHERE started_at >= v_astart AND started_at < v_aend),
      'data_freshness_hours', (SELECT app.kpi(round(extract(epoch FROM now() - max(computed_at)) / 3600, 1), 'hours',
                                              'hours since the last nightly analytics snapshot', jsonb_build_object('last_snapshot', max(computed_at)))
                                 FROM public.customer_metrics_daily),
      'prediction_coverage', app.kpi(app.ratio(s.predicted, s.customers), 'ratio', 'customers with an expected next purchase from their own purchase history / customers with a purchase',
                                     jsonb_build_object('predicted', s.predicted, 'customers', s.customers, 'seller_median_fallback', s.predicted_fallback)),
      'segment_drift', CASE WHEN v_drift IS NULL THEN app.kpi_na('total variation distance of segment shares vs the start of the period', 'no nightly snapshot for the start of the period')
                            ELSE app.kpi(v_drift, 'ratio', 'total variation distance of segment shares vs the start of the period (0 = same mix)',
                                         jsonb_build_object('now', s.seg, 'then', v_prev_seg)) END,
      'model_latency', (SELECT CASE WHEN x.id IS NULL THEN app.kpi_na('duration of the latest churn scoring run', 'no scoring run yet')
                                    ELSE app.kpi(x.duration_ms, 'ms', 'duration of the latest churn scoring run',
                                                 jsonb_build_object('scored', x.rows, 'as_of', x.as_of, 'source', x.detail ->> 'source')) END
                          FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                           ORDER BY created_at DESC LIMIT 1) x ON true),
      'model_drift', (SELECT CASE WHEN x.psi IS NULL THEN app.kpi_na('PSI of churn scores vs the champion''s validation scores', 'no champion model scored yet (rule fallback has no baseline)')
                                  ELSE app.kpi(x.psi, 'psi', 'PSI of churn scores vs the champion''s validation scores (≥ 0.2 = drift)',
                                               jsonb_build_object('drift', x.drift_flag, 'as_of', x.as_of, 'model_version', x.detail ->> 'model_version')) END
                        FROM (SELECT NULL::uuid AS id) d LEFT JOIN LATERAL (SELECT * FROM public.ml_runs WHERE model_key = 'churn_logreg' AND run_type = 'score'
                                                         ORDER BY created_at DESC LIMIT 1) x ON true),
      'api_error_rate', app.kpi_na('5xx / all API responses', 'API responses are not counted yet')));
END
$function$;
CREATE OR REPLACE FUNCTION app.submit_campaign_at(p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller   uuid := app.require_seller();
  c          public.campaigns%ROWTYPE;
  s          public.messaging_settings%ROWTYPE;
  v_reason   text;
  v_event_ok boolean := false;
  v_t        integer;  v_c integer;  v_x integer;
  v_cost     numeric;
  v_d        numeric;  v_u numeric;
  v_upl      jsonb;
  v_est      jsonb := NULL;
  v_delta    numeric;
  v_risk     numeric;
  v_triggers text[] := ARRAY[]::text[];
  v_needs    boolean;
  v_result   jsonb;
  v_claims   text[];
  v_power    jsonb;
  v_upl_tgt  text;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = v_seller FOR UPDATE;
  IF NOT FOUND THEN
    RAISE EXCEPTION 'campaign not found' USING ERRCODE = 'P0002';
  END IF;
  IF c.status <> 'draft' THEN
    RETURN jsonb_build_object('accepted', false, 'reason', 'not_draft', 'status', c.status);
  END IF;

  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  IF NOT FOUND THEN
    s.daily_message_cap := 3; s.cost_per_message_sms := 100; s.cost_per_message_email := 20;
    s.cost_per_message_push := 0; s.high_risk_threshold := 70; s.max_discount_pct := 30;
    s.large_discount_pct := 15; s.bulk_audience_threshold := 100; s.min_group_size := 10;
    s.unproven_uplift_cap_pp := 10;
  END IF;

  -- GR-05: deadlines only with a real, future calendar event
  IF c.calendar_event_id IS NOT NULL THEN
    SELECT coalesce(e.end_date, e.event_date) >= p_as_of INTO v_event_ok
    FROM public.events_calendar e WHERE e.seller_id = v_seller AND e.id = c.calendar_event_id;
  END IF;
  v_reason := public.validate_campaign_message(c.message, coalesce(v_event_ok, false));
  v_claims := app.message_claims(c.message);
  IF v_reason IS NULL AND c.incentive_discount_pct > s.max_discount_pct THEN
    v_reason := 'discount_above_max';
  END IF;
  IF v_reason IS NOT NULL THEN
    UPDATE public.campaigns SET decision_note = v_reason WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', v_reason);
  END IF;

  -- Uplift targeting (migration 0045): only when the campaign asks for it (inclusion_rules.min_predicted_uplift_pp)
  -- AND a validated uplift model scored customers in the last 14 days; otherwise the rule is not applied (and says so).
  v_upl_tgt := CASE
    WHEN c.inclusion_rules ->> 'min_predicted_uplift_pp' IS NULL THEN 'off'
    WHEN NOT EXISTS (SELECT 1 FROM public.ml_models m WHERE m.seller_id = v_seller AND m.model_key = 'uplift_tlearner' AND m.status = 'champion')
      OR NOT EXISTS (SELECT 1 FROM public.uplift_scores u WHERE u.seller_id = v_seller AND u.as_of > p_as_of - 14 AND u.as_of <= p_as_of)
      THEN 'no_validated_model'
    ELSE 'applied' END;

  -- Audience snapshot (rebuilt on every submit while in draft; groups are a pure
  -- function of campaign and customer, so they never change between rebuilds).
  DELETE FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;
  INSERT INTO public.campaign_assignments (seller_id, campaign_id, customer_id, group_name, exclusion_reason, bucket, segment)
  SELECT v_seller, c.id, r.customer_id,
         CASE WHEN x.reason IS NOT NULL THEN 'excluded'
              WHEN app.campaign_bucket(c.id, r.customer_id) < c.control_group_pct THEN 'control'
              ELSE 'treatment' END,
         x.reason,
         app.campaign_bucket(c.id, r.customer_id),
         r.segment
  FROM public.customer_rfm(p_as_of) r
  JOIN public.customers cu ON cu.seller_id = r.seller_id AND cu.id = r.customer_id
  CROSS JOIN LATERAL (
    SELECT CASE
      -- global holdout (0043): a stable random share of customers gets no marketing at all
      WHEN app.in_global_holdout(v_seller, r.customer_id) THEN 'global_holdout'
      WHEN NOT app.channel_consent(cu.consent_sms, cu.consent_email, c.channel) THEN 'no_consent'
      WHEN cu.archived_for_marketing THEN 'archived_for_marketing'
      -- message fatigue (0047): N messages in a row without a purchase -> a cooldown
      WHEN app.is_fatigued(v_seller, r.customer_id, app.day_start(p_as_of)) THEN 'message_fatigue'
      WHEN c.channel = 'sms' AND coalesce(cu.phone, '') = '' THEN 'no_phone'
      WHEN c.channel = 'email' AND coalesce(cu.email, '') = '' THEN 'no_email'
      -- self-correction (migration 0036): an objective × segment the owner suppressed after it measured unprofitable
      WHEN app.uplift_suppressed(v_seller, c.objective, r.segment, p_as_of) THEN 'uplift_suppressed'
      -- uplift model (0045): the message is not expected to change this customer's behaviour enough
      WHEN v_upl_tgt = 'applied' AND EXISTS (
        SELECT 1 FROM public.uplift_scores u WHERE u.seller_id = v_seller AND u.customer_id = r.customer_id
           AND u.uplift_pp < (c.inclusion_rules ->> 'min_predicted_uplift_pp')::numeric) THEN 'low_predicted_uplift'
      -- frequency protection across campaigns (exclusion_rules.recently_messaged_days)
      WHEN (c.exclusion_rules ->> 'recently_messaged_days') IS NOT NULL AND EXISTS (
        SELECT 1 FROM public.campaign_logs l
         WHERE l.seller_id = v_seller AND l.customer_id = r.customer_id AND l.campaign_id <> c.id
           AND l.status NOT IN ('suppressed', 'failed')
           AND l.queued_at > app.day_start(p_as_of) - make_interval(days => (c.exclusion_rules ->> 'recently_messaged_days')::integer))
        THEN 'recently_messaged'
    END AS reason
  ) x
  WHERE r.seller_id = v_seller
    -- inclusion (PDF §13): segments (empty = any), explicit customers, recency range, minimum orders, cities
    AND (jsonb_array_length(c.audience -> 'segments') = 0
         OR r.segment IN (SELECT jsonb_array_elements_text(c.audience -> 'segments')))
    AND (c.inclusion_rules -> 'customer_ids' IS NULL
         OR r.customer_id::text IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'customer_ids')))
    AND (c.inclusion_rules ->> 'min_recency_days' IS NULL OR r.recency_days >= (c.inclusion_rules ->> 'min_recency_days')::integer)
    AND (c.inclusion_rules ->> 'max_recency_days' IS NULL OR r.recency_days <= (c.inclusion_rules ->> 'max_recency_days')::integer)
    AND (c.inclusion_rules ->> 'min_orders' IS NULL OR r.lifetime_orders >= (c.inclusion_rules ->> 'min_orders')::integer)
    AND (c.inclusion_rules -> 'cities' IS NULL OR cu.city IN (SELECT jsonb_array_elements_text(c.inclusion_rules -> 'cities')))
    -- exclusion: segments and explicit customers
    AND NOT (r.segment IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'segments', '[]'::jsonb))))
    AND NOT (r.customer_id::text IN (SELECT jsonb_array_elements_text(coalesce(c.exclusion_rules -> 'customer_ids', '[]'::jsonb))));

  SELECT count(*) FILTER (WHERE group_name = 'treatment'),
         count(*) FILTER (WHERE group_name = 'control'),
         count(*) FILTER (WHERE group_name = 'excluded')
    INTO v_t, v_c, v_x
  FROM public.campaign_assignments WHERE seller_id = v_seller AND campaign_id = c.id;

  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars)   -- per SMS part (0057)
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;

  -- Budget: the expected message cost (plus, for a wallet credit, the most that can be
  -- credited: every treated customer) must fit the campaign budget.
  IF c.budget IS NOT NULL AND v_cost + v_t * coalesce(c.incentive_wallet_amount, 0) > c.budget THEN   -- amount is NULL unless a wallet credit
    UPDATE public.campaigns SET decision_note = 'over_budget' WHERE id = c.id;
    RETURN jsonb_build_object('accepted', false, 'reason', 'over_budget', 'expected_message_cost', v_cost, 'budget', c.budget,
      'wallet_exposure', CASE WHEN c.incentive_type = 'wallet_credit' THEN v_t * c.incentive_wallet_amount END);
  END IF;

  -- GR-06: expected incremental net profit of a discount must be positive.
  -- The uplift is not taken on trust (review M-04): app.discount_uplift_evidence
  -- returns the uplift this seller's own measured discount campaigns support
  -- (lower 95% bound), or, with no history, the asserted value capped by
  -- unproven_uplift_cap_pp. The asserted value can only lower it.
  -- Per treated customer i over the attribution window W:
  --   p0_i = min(1, W / IPI_i)            organic purchase probability
  --   p1_i = min(1, p0_i + uplift)        with the offer
  --   Δ_i  = p1_i·AOV_i·(m_i − d) − p0_i·AOV_i·m_i
  -- ΔNetProfit_expected = Σ Δ_i − message cost. Organic buyers also take the
  -- discount, which is exactly why "valuable" customers often fail this test.
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- GR-06 for a wallet credit (migration 0024). Same evidence rule as a discount
  -- (app.incentive_uplift_evidence over measured wallet campaigns, else the
  -- asserted value capped). Every buyer in the window is assumed to spend the
  -- whole credit, organic buyers included:
  --   Δ_i = p1·AOV·m − p1·credit − p0·AOV·m
  IF c.incentive_type = 'wallet_credit' THEN
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'wallet_credit', c.incentive_wallet_amount,
             'valid_days', c.incentive_valid_days,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_credit_spent', round(sum(p1 * c.incentive_wallet_amount), 0),
             'expected_profit_with_offer', round(sum(p1 * aov * margin), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·m − p1·credit − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * margin) - sum(p1 * c.incentive_wallet_amount) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
    v_est := v_est || jsonb_build_object('expected_delta_net_profit', v_delta);
    IF coalesce(v_delta, 0) <= 0 THEN
      UPDATE public.campaigns
         SET decision_note = 'non_incremental_profit',
             risk = jsonb_build_object('incentive_estimate', v_est)
       WHERE id = c.id;
      RETURN jsonb_build_object('accepted', false, 'reason', 'non_incremental_profit', 'estimate', v_est);
    END IF;
  END IF;

  -- Risk (kit formula) + hard triggers (CLAUDE.md GR-07)
  v_risk := round(
      0.35 * least(c.incentive_discount_pct / nullif(s.max_discount_pct, 0), 1) * 100
    + 0.35 * least(v_t::numeric / s.bulk_audience_threshold, 1) * 100
    + 0.30 * CASE WHEN c.is_sensitive THEN 100 ELSE 0 END, 1);
  IF v_risk >= s.high_risk_threshold THEN v_triggers := array_append(v_triggers, 'risk_score'); END IF;
  IF c.incentive_type <> 'none' THEN v_triggers := array_append(v_triggers, 'incentive'); END IF;
  IF v_upl ->> 'source' = 'asserted_unproven' THEN v_triggers := array_append(v_triggers, 'unproven_uplift'); END IF;
  IF c.incentive_discount_pct >= s.large_discount_pct THEN v_triggers := array_append(v_triggers, 'large_discount'); END IF;
  IF v_t >= s.bulk_audience_threshold THEN v_triggers := array_append(v_triggers, 'bulk_audience'); END IF;
  IF c.is_sensitive THEN v_triggers := array_append(v_triggers, 'sensitive_content'); END IF;
  -- A deadline backed by a real calendar event still needs a human to confirm it (GR-05/GR-07).
  IF 'deadline' = ANY (v_claims) THEN v_triggers := array_append(v_triggers, 'deadline_claim'); END IF;
  v_needs := cardinality(v_triggers) > 0;

  -- Statistical power (migration 0042): can this audience detect the effect we hope for? Advisory, never a block.
  v_power := app.campaign_power(v_seller, c.id, p_as_of, c.attribution_window_days, c.control_group_pct,
    coalesce(v_upl, app.message_uplift_evidence(v_seller, c.objective, coalesce(s.unproven_message_uplift_pp, 2))));

  v_result := jsonb_build_object(
    'risk_score', v_risk,
    'approval_triggers', to_jsonb(v_triggers),
    'audience', jsonb_build_object('treatment', v_t, 'control', v_c, 'excluded', v_x),
    'expected_message_cost', v_cost,
    'thresholds', jsonb_build_object('high_risk', s.high_risk_threshold, 'large_discount_pct', s.large_discount_pct,
                                     'bulk_audience', s.bulk_audience_threshold, 'max_discount_pct', s.max_discount_pct,
                                     'min_group_size', s.min_group_size),
    'measurable', v_t >= s.min_group_size AND v_c >= s.min_group_size,
    'incentive_estimate', v_est,
    'power', v_power,
    'uplift_targeting', jsonb_build_object('status', v_upl_tgt, 'min_predicted_uplift_pp', c.inclusion_rules -> 'min_predicted_uplift_pp',
                                           'excluded', (SELECT count(*) FROM public.campaign_assignments x
                                                         WHERE x.seller_id = v_seller AND x.campaign_id = c.id AND x.exclusion_reason = 'low_predicted_uplift')),
    'as_of', p_as_of);

  UPDATE public.campaigns
     SET risk = v_result, requires_approval = v_needs, audience_as_of = p_as_of,
         submitted_at = now(), decision_note = NULL, approved_by = NULL, approved_at = NULL,
         status = CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END
   WHERE id = c.id;

  RETURN jsonb_build_object('accepted', true,
                            'status', CASE WHEN v_needs THEN 'pending_approval' ELSE 'approved' END) || v_result;
END
$function$;
CREATE OR REPLACE FUNCTION app.incentive_estimate(p_seller uuid, p_campaign_id uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 STABLE
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := p_seller;
  c        public.campaigns%ROWTYPE;
  s        public.messaging_settings%ROWTYPE;
  v_t      integer;
  v_cost   numeric;
  v_d      numeric;  v_u numeric;
  v_upl    jsonb;
  v_est    jsonb;
  v_delta  numeric;
BEGIN
  SELECT * INTO c FROM public.campaigns WHERE id = p_campaign_id AND seller_id = p_seller;
  IF NOT FOUND OR c.incentive_type NOT IN ('discount', 'wallet_credit') THEN RETURN NULL; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = p_seller;
  IF NOT FOUND THEN
    s.cost_per_message_sms := 100; s.cost_per_message_email := 20; s.cost_per_message_push := 0; s.unproven_uplift_cap_pp := 10;
  END IF;
  SELECT count(*) INTO v_t FROM public.campaign_assignments
   WHERE seller_id = p_seller AND campaign_id = c.id AND group_name = 'treatment';
  v_cost := v_t * CASE c.channel WHEN 'sms' THEN s.cost_per_message_sms * app.sms_parts(c.message, s.sms_footer_chars)   -- per SMS part (0057)
                                 WHEN 'email' THEN s.cost_per_message_email
                                 ELSE s.cost_per_message_push END;
  IF c.incentive_type = 'discount' THEN
    v_d := c.incentive_discount_pct / 100;
    v_upl := app.uplift_for_window(app.discount_uplift_evidence(v_seller, c.id, c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'discount_pct', c.incentive_discount_pct,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_profit_with_offer', round(sum(p1 * aov * (margin - v_d)), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·(m−d) − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * (margin - v_d)) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
  ELSE
    v_upl := app.uplift_for_window(app.incentive_uplift_evidence(v_seller, c.id, 'wallet_credit', c.expected_uplift_pct, s.unproven_uplift_cap_pp), c.attribution_window_days);
    v_u := (v_upl ->> 'used_uplift_pp')::numeric / 100;
    WITH m AS (
      SELECT op.p0, op.source AS p0_source,
             coalesce(r.aov, 0) AS aov,
             coalesce((r.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
      FROM public.customer_rfm(p_as_of) r
      JOIN public.campaign_assignments a
        ON a.seller_id = r.seller_id AND a.customer_id = r.customer_id
       AND a.campaign_id = c.id AND a.group_name = 'treatment'
      CROSS JOIN LATERAL app.organic_p0(v_seller, r.customer_id, p_as_of, c.attribution_window_days, r.ipi_days) op
      WHERE r.seller_id = v_seller
    ), d AS (
      SELECT coalesce(p0, 0) AS p0, least(1, coalesce(p0, 0) + v_u) AS p1, aov, margin, p0_source FROM m
    )
    SELECT jsonb_build_object(
             'treated_customers', count(*),
             'avg_organic_purchase_probability', round(avg(p0), 3),
             'organic_p0_from_model', count(*) FILTER (WHERE p0_source <> 'rule'),
             'organic_p0_rule', 'next-purchase model (30-day probability -> W days at a constant rate) when scored in the last 7 days, else min(1, W/IPI)',
             'expected_uplift_pp', (v_upl ->> 'used_uplift_pp')::numeric,
             'uplift', v_upl,
             'wallet_credit', c.incentive_wallet_amount,
             'valid_days', c.incentive_valid_days,
             'avg_order_value', round(avg(aov), 0),
             'avg_margin', round(avg(margin), 4),
             'expected_credit_spent', round(sum(p1 * c.incentive_wallet_amount), 0),
             'expected_profit_with_offer', round(sum(p1 * aov * margin), 0),
             'expected_profit_without_offer', round(sum(p0 * aov * margin), 0),
             'message_cost', v_cost,
             'formula', 'Σ[p1·AOV·m − p1·credit − p0·AOV·m] − cost, p0 = min(1, W/IPI)'),
           round(sum(p1 * aov * margin) - sum(p1 * c.incentive_wallet_amount) - sum(p0 * aov * margin), 0) - v_cost
      INTO v_est, v_delta
    FROM d;
  END IF;
  RETURN v_est || jsonb_build_object('expected_delta_net_profit', v_delta, 'as_of', p_as_of);
END
$function$;
CREATE OR REPLACE FUNCTION app.campaign_power(p_seller uuid, p_campaign_id uuid, p_as_of date, p_window integer, p_control_pct numeric, p_evidence jsonb)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH aud AS (
    SELECT a.group_name, op.p0
    FROM public.campaign_assignments a
    JOIN public.customer_rfm(p_as_of) r ON r.seller_id = a.seller_id AND r.customer_id = a.customer_id
    CROSS JOIN LATERAL app.organic_p0(p_seller, a.customer_id, p_as_of, p_window, r.ipi_days) op
    WHERE a.seller_id = p_seller AND a.campaign_id = p_campaign_id AND a.group_name IN ('treatment', 'control')
  ), g AS (
    SELECT count(*) FILTER (WHERE group_name = 'treatment')::numeric AS nt,
           count(*) FILTER (WHERE group_name = 'control')::numeric AS nc,
           coalesce(avg(p0), 0) AS p0
    FROM aud
  ), eff AS (
    SELECT CASE
             WHEN p_evidence ->> 'source' = 'measured' THEN
               greatest(0, (p_evidence ->> 'measured_uplift_pp')::numeric - 196 * sqrt(
                 coalesce((p_evidence -> 'treatment' ->> 'conversion_rate')::numeric * (1 - (p_evidence -> 'treatment' ->> 'conversion_rate')::numeric)
                          / nullif((p_evidence -> 'treatment' ->> 'customers')::numeric, 0), 0)
               + coalesce((p_evidence -> 'control' ->> 'conversion_rate')::numeric * (1 - (p_evidence -> 'control' ->> 'conversion_rate')::numeric)
                          / nullif((p_evidence -> 'control' ->> 'customers')::numeric, 0), 0)))
               * least(1, p_window / nullif((p_evidence ->> 'measured_window_days')::numeric, 0))
             ELSE greatest(0, coalesce((p_evidence ->> 'used_uplift_pp')::numeric, 0))
           END / 100 AS d,
           CASE WHEN p_evidence ->> 'source' = 'measured' THEN 'measured_lower_95' ELSE 'assumed' END AS d_source
  ), calc AS (
    SELECT g.*, eff.d, eff.d_source, 2.801585::numeric AS z,
           greatest(least(g.p0, 0.995), 0.005) AS pc,
           greatest(least(g.p0 + eff.d / 2, 0.995), 0.005) AS pbar,
           greatest(least(p_control_pct / 100, 0.95), 0.05) AS cs
    FROM g CROSS JOIN eff
  )
  SELECT jsonb_build_object(
    'treatment', nt::integer, 'control', nc::integer,
    'organic_rate', round(p0, 4),
    'window_days', p_window,
    'mde_pp', CASE WHEN nt > 0 AND nc > 0 THEN round(100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)), 2) END,
    'planning_uplift_pp', round(100 * d, 2),
    'planning_uplift_source', d_source,
    'needed_audience', CASE WHEN d > 0 THEN ceil(z * z * pbar * (1 - pbar) * (1 / (1 - cs) + 1 / cs) / (d * d))::integer END,
    'verdict', CASE WHEN nt = 0 OR nc = 0 THEN 'no_experiment'
                    WHEN d <= 0 THEN 'no_expected_effect'
                    WHEN 100 * z * sqrt(pc * (1 - pc) * (1 / nt + 1 / nc)) <= 100 * d THEN 'adequate'
                    ELSE 'underpowered' END,
    'rule', 'MDE = 2.8016 * sqrt(p0(1-p0)(1/n_t+1/n_c)) (two-sided 95%, power 80%); needed N for the planning uplift d at this control share')
  FROM calc
$function$;
CREATE OR REPLACE FUNCTION public.generate_suggestions(p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller  uuid := app.require_seller();
  s         public.messaging_settings%ROWTYPE;
  v_now     timestamptz := now();
  v_exp     timestamptz := now() + interval '7 days';
  v_cost    numeric;
  v_upl_wb  jsonb;  v_upl_re jsonb;  v_upl_xs jsonb;  v_upl_wl jsonb;  v_upl_dc jsonb;  v_d numeric;
  v_unresp  uuid[];
  v_expired integer;  v_new integer := 0;  v_n integer;
BEGIN
  IF p_as_of IS NULL THEN RAISE EXCEPTION 'p_as_of is required' USING ERRCODE = '22023'; END IF;
  SELECT * INTO s FROM public.messaging_settings WHERE seller_id = v_seller;
  -- one message = as many SMS parts as the longest text these suggestions can send (with the opt-out link);
  -- the real text is chosen at execution, so the gate prices the worst case (0057)
  v_cost := coalesce(s.cost_per_message_sms, 100) * (
    SELECT max(app.sms_parts(t, s.sms_footer_chars)) FROM (SELECT sl.name FROM public.sellers sl WHERE sl.id = v_seller) st,
      LATERAL (VALUES (app.suggestion_message('winback', 0, st.name)), (app.suggestion_message('winback', 1, st.name)),
                      (app.suggestion_message('cross_sell', 0, st.name, repeat('x', greatest(40, coalesce((SELECT max(length(p.name))
                         FROM public.products p WHERE p.seller_id = v_seller AND p.is_active), 0))))),
                      (app.wallet_credit_message(st.name, 9999999, 30)), (app.targeted_discount_message(st.name, 50, 30))) m(t));
  v_upl_wb := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_re := app.message_uplift_evidence(v_seller, 'winback', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_xs := app.message_uplift_evidence(v_seller, 'cross_sell', coalesce(s.unproven_message_uplift_pp, 2));
  v_upl_dc := app.incentive_uplift_evidence(v_seller, NULL, 'discount', coalesce(s.unproven_discount_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  v_d := least(coalesce(s.targeted_discount_pct, 10), coalesce(s.max_discount_pct, 30)) / 100;
  -- categories whose sales do not rise with discount depth (95%, migration 0049): no discount step there
  v_unresp := ARRAY(SELECT r.category_id FROM public.category_discount_response(p_as_of) r WHERE r.verdict = 'unresponsive');
  v_upl_wl := app.incentive_uplift_evidence(v_seller, NULL, 'wallet_credit', coalesce(s.unproven_wallet_uplift_pp, 5),
                                            coalesce(s.unproven_uplift_cap_pp, 10));
  -- suggestions act within 7 days; uplift measured over longer campaign windows is scaled down (0040)
  v_upl_wb := app.uplift_for_window(v_upl_wb, 7); v_upl_re := app.uplift_for_window(v_upl_re, 7);
  v_upl_xs := app.uplift_for_window(v_upl_xs, 7); v_upl_dc := app.uplift_for_window(v_upl_dc, 7);
  v_upl_wl := app.uplift_for_window(v_upl_wl, 7);

  -- open suggestions past their expiry are closed first
  UPDATE public.smart_suggestions SET status = 'expired'
   WHERE seller_id = v_seller AND status IN ('draft', 'pending_approval', 'approved', 'scheduled') AND expires_at <= v_now;
  GET DIAGNOSTICS v_expired = ROW_COUNT;

  -- ---- customer engine ------------------------------------------------------
  WITH r AS (
    SELECT x.*, coalesce((x.evidence -> 'values' ->> 'avg_margin')::numeric, 0) AS margin
    FROM public.customer_rfm(p_as_of) x
    WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment IN ('At Risk', 'Churned', 'VIP', 'New')
  ),
  failures AS (                -- earlier executed suggestions for the customer that did not bring a purchase
    SELECT ss.customer_id, count(*) AS n
    FROM public.smart_suggestions ss
    WHERE ss.seller_id = v_seller AND ss.status = 'executed' AND ss.result_type = 'no_purchase'
      AND ss.suggestion_type IN ('winback', 'reactivation') AND ss.executed_at > v_now - interval '180 days'
    GROUP BY ss.customer_id
  ),
  plan AS (
    SELECT r.*, coalesce(f.n, 0) AS failed,
           CASE r.segment WHEN 'At Risk' THEN 'winback' WHEN 'Churned' THEN 'reactivation'
                          WHEN 'VIP' THEN 'vip_care' ELSE 'welcome' END AS stype,
           CASE r.segment WHEN 'At Risk' THEN v_upl_wb WHEN 'Churned' THEN v_upl_re END AS upl,
           coalesce(ps.band, 'unknown') AS ps_band, ps.score AS ps_score
    FROM r LEFT JOIN failures f ON f.customer_id = r.customer_id
    LEFT JOIN public.price_sensitivity(p_as_of) ps ON ps.customer_id = r.customer_id
  ),
  valued AS (
    SELECT p.*,
           least(4, p.failed)::smallint AS step,
           -- winback / reactivation: expected incremental profit of one message
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0), 0) END AS e_rev,
           CASE WHEN p.upl IS NOT NULL
                THEN round((p.upl ->> 'used_uplift_pp')::numeric / 100 * coalesce(p.aov, 0) * p.margin, 0) - v_cost END AS e_np
    FROM plan p
  ),
  priced AS (                  -- ladder steps 2 (wallet credit) and 3 (targeted discount): organic buyers take the incentive too (GR-06)
    SELECT v.*, w.credit, w.p0, w.p0_source, w.p1, w.p1d,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL
           THEN round(w.p1 * coalesce(v.aov, 0) * v.margin - w.p1 * w.credit - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL
           THEN round(w.p1d * coalesce(v.aov, 0) * (v.margin - v_d) - w.p0 * coalesce(v.aov, 0) * v.margin, 0) - v_cost
           ELSE v.e_np END AS e_np_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round((w.p1 - w.p0) * coalesce(v.aov, 0), 0)
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * (1 - v_d) - w.p0 * coalesce(v.aov, 0), 0)
           ELSE v.e_rev END AS e_rev_f,
      CASE WHEN v.step = 2 AND v.upl IS NOT NULL THEN round(w.p1 * w.credit, 0) + v_cost
           WHEN v.step = 3 AND v.upl IS NOT NULL THEN round(w.p1d * coalesce(v.aov, 0) * v_d, 0) + v_cost
           ELSE v_cost END AS e_cost_f
    FROM valued v
    CROSS JOIN LATERAL (
      SELECT app.wallet_credit_tier(v.aov, coalesce(s.wallet_credit_pct_of_aov, 5), coalesce(s.wallet_credit_max, 200000)) AS credit,
             op.p0, op.source AS p0_source,
             least(1, op.p0 + (v_upl_wl ->> 'used_uplift_pp')::numeric / 100) AS p1,
             least(1, op.p0 + (v_upl_dc ->> 'used_uplift_pp')::numeric / 100) AS p1d
      FROM app.organic_p0(v_seller, v.customer_id, p_as_of, 7, v.ipi_days) op
    ) w
  ),
  shaped AS (
    SELECT v.*,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'no_action'
        -- PDF §8: money does not move an insensitive buyer (low: no credit, no discount; medium: no discount)
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium'))) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp) THEN 'no_action'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'no_action'
        ELSE v.stype END AS final_type,
      CASE
        WHEN v.stype IN ('winback', 'reactivation') AND v.step >= 4 THEN 'escalation_exhausted'
        WHEN v.stype IN ('winback', 'reactivation') AND ((v.step = 2 AND v.ps_band = 'low') OR (v.step = 3 AND v.ps_band IN ('low', 'medium')))
          THEN 'price_sensitivity_' || v.ps_band
        WHEN v.stype IN ('winback', 'reactivation') AND v.step = 3 AND app.customer_top_category(v_seller, v.customer_id, p_as_of) = ANY (v_unresp)
          THEN 'category_unresponsive_to_discount'
        WHEN v.stype IN ('winback', 'reactivation') AND v.e_np_f <= 0 THEN 'expected_net_profit_not_positive'
        WHEN v.stype = 'winback' THEN 'segment_at_risk'
        WHEN v.stype = 'reactivation' THEN 'segment_churned'
        WHEN v.stype = 'vip_care' THEN 'segment_vip'
        ELSE 'segment_new' END AS reason,
      CASE WHEN v.stype IN ('winback', 'reactivation')
           THEN (ARRAY['none', 'none', 'wallet_credit', 'discount', 'none'])[v.step + 1] ELSE 'none' END AS incentive
    FROM priced v
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, ladder_step, status, approved_at, decision_note,
      idempotency_key, expires_at)
    SELECT v_seller, sh.customer_id, 'customer', sh.final_type,
      CASE sh.final_type
        WHEN 'winback' THEN 'پیام بازگشت برای مشتری در معرض ریزش'
        WHEN 'reactivation' THEN 'فعال‌سازی دوباره مشتری ارزشمند ازدست‌رفته'
        WHEN 'vip_care' THEN 'قدردانی و خدمت ویژه برای مشتری VIP'
        WHEN 'welcome' THEN 'خوشامد و معرفی دسته‌ها به مشتری تازه'
        ELSE 'بدون اقدام' END,
      CASE
        WHEN sh.final_type = 'no_action' AND sh.reason = 'escalation_exhausted'
          THEN 'چهار اقدام قبلی برای این مشتری خریدی نیاورد؛ پیام‌رسانی به او متوقف می‌شود (تکرار کورکورانه ممنوع).'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_low'
          THEN 'این مشتری به قیمت حساس نیست؛ شارژ یا تخفیف سود افزایشی نمی‌آورد. به‌جای آن خدمت ویژه، اطلاع محصول جدید یا بسته‌بندی هدیه مناسب است.'
        WHEN sh.final_type = 'no_action' AND sh.reason = 'price_sensitivity_medium'
          THEN 'حساسیت قیمت این مشتری متوسط است؛ تخفیف نقدی نمی‌گیرد. به‌جای آن باندل، ارسال رایگان یا مزیت خدماتی مناسب است.'
        WHEN sh.final_type = 'no_action'
          THEN 'سود خالص افزایشی مورد انتظار یک پیام برای این مشتری مثبت نیست؛ پیامی فرستاده نمی‌شود.'
        WHEN sh.final_type IN ('winback', 'reactivation') THEN
          (ARRAY['پیام خدماتی و یادآوری بدون مشوق.', 'درخواست بازخورد: چرا مدتی خرید نکرده است؟',
                 format('شارژ کیف پول %s تومانی با مهلت %s روز به‌جای تخفیف (نیاز به تأیید).',
                        app.fa_number(sh.credit), app.fa_number(coalesce(s.wallet_credit_valid_days, 14))),
                 format('تخفیف هدفمند %s٪ با مهلت ۷ روز؛ فقط با سود خالص افزایشی مثبت و تأیید مالک.', app.fa_number(v_d * 100))])[sh.step + 1]
        WHEN sh.final_type = 'vip_care' THEN 'تشکر شخصی، دسترسی زودهنگام یا خدمت ویژه؛ بدون تخفیف غیرضروری (GR-06).'
        ELSE 'پیام خوشامد و معرفی دسته‌های پرفروش فروشگاه.' END,
      sh.reason,
      jsonb_build_object('segment', sh.segment, 'r_score', sh.r_score, 'f_score', sh.f_score, 'm_score', sh.m_score,
        'recency_days', sh.recency_days, 'frequency', sh.frequency, 'aov', sh.aov, 'margin', round(sh.margin, 4),
        'churn_probability', sh.churn_probability, 'message_cost', v_cost, 'uplift', sh.upl,
        'price_sensitivity', jsonb_build_object('score', sh.ps_score, 'band', sh.ps_band),
        'ladder', jsonb_build_object('previous_failures', sh.failed, 'step', sh.step,
                                     'steps', jsonb_build_array('service_message', 'feedback_request', 'wallet_credit', 'targeted_discount', 'stop')),
        'formula', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2
                        THEN 'p1 x AOV x margin - p1 x credit - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL AND sh.step = 3
                        THEN 'p1 x AOV x (margin - d) - p0 x AOV x margin - message cost'
                        WHEN sh.upl IS NOT NULL THEN 'uplift x AOV x margin - message cost' END,
        'wallet', CASE WHEN sh.upl IS NOT NULL AND sh.step = 2 THEN jsonb_build_object(
          'credit_amount', sh.credit, 'valid_days', coalesce(s.wallet_credit_valid_days, 14),
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_credit', round(sh.p1, 3),
          'uplift', v_upl_wl, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer spends the whole credit') END,
        'discount', CASE WHEN sh.upl IS NOT NULL AND sh.step = 3 THEN jsonb_build_object(
          'discount_pct', v_d * 100, 'valid_days', 7,
          'organic_purchase_probability', round(sh.p0, 3), 'organic_probability_source', sh.p0_source, 'purchase_probability_with_discount', round(sh.p1d, 3),
          'uplift', v_upl_dc, 'rule', 'p0 = next-purchase model over 7 days when scored, else min(1, 7 / IPI); p1 = min(1, p0 + uplift); every buyer in the window takes the discount') END),
      CASE WHEN sh.upl IS NULL THEN 0.5
           WHEN sh.upl ->> 'source' = 'measured' THEN 0.7 ELSE 0.3 END,
      coalesce(sh.e_rev_f, 0), CASE WHEN sh.final_type = 'no_action' THEN 0 ELSE sh.e_cost_f END, coalesce(sh.e_np_f, 0),
      CASE WHEN sh.final_type = 'no_action' THEN 'low'
           WHEN sh.incentive = 'discount' THEN 'high' WHEN sh.incentive = 'wallet_credit' THEN 'medium' ELSE 'low' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE 'sms' END,
      CASE sh.final_type WHEN 'vip_care' THEN 'exclusive' WHEN 'welcome' THEN 'welcoming'
                         WHEN 'no_action' THEN 'neutral' ELSE 'empathetic' END,
      CASE WHEN sh.final_type = 'no_action' THEN 'none' ELSE sh.incentive END,
      CASE WHEN sh.stype IN ('winback', 'reactivation') THEN sh.step END,
      CASE WHEN sh.final_type = 'no_action' THEN 'cancelled'
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN 'pending_approval' ELSE 'approved' END,
      CASE WHEN sh.final_type <> 'no_action' AND sh.incentive NOT IN ('wallet_credit', 'discount') THEN v_now END,
      CASE WHEN sh.final_type = 'no_action' THEN 'no action: ' || sh.reason
           WHEN sh.incentive IN ('wallet_credit', 'discount') THEN NULL ELSE 'auto: low risk' END,
      format('%s:%s:%s', sh.stype, sh.customer_id, p_as_of), v_exp
    FROM shaped sh
    WHERE NOT EXISTS (                       -- one open suggestion per customer and type at a time
      SELECT 1 FROM public.smart_suggestions o
       WHERE o.seller_id = v_seller AND o.customer_id = sh.customer_id AND o.suggestion_type = sh.final_type
         AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- recommender: cross-sell for Opportunity customers (PDF §7) ------------
  WITH sig AS (
    SELECT bs.antecedent_product_id, bs.consequent_product_id, bs.p_value, bs.q_value, bs.lift_lo, bs.lift_hi
    FROM public.basket_rule_significance(p_as_of) bs WHERE bs.recommendable
  ),
  rules AS (
    -- only rules that are not chance (Fisher q, lower lift bound > 1) and whose add-on is active and in stock (migration 0037)
    SELECT ar.*, sig.p_value, sig.q_value, sig.lift_lo, sig.lift_hi FROM public.product_affinity_rules ar
    JOIN sig ON sig.antecedent_product_id = ar.antecedent_product_id AND sig.consequent_product_id = ar.consequent_product_id
     WHERE ar.seller_id = v_seller
       AND ar.as_of = (SELECT max(as_of) FROM public.product_affinity_rules WHERE seller_id = v_seller AND as_of <= p_as_of)
  ),
  stock AS (SELECT i.product_id, i.on_hand FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller),
  bought AS (
    SELECT DISTINCT i.customer_id, it.product_id
    FROM public.v_valid_invoices i
    JOIN public.invoice_items it ON it.seller_id = i.seller_id AND it.invoice_id = i.id
    WHERE i.seller_id = v_seller AND i.status = 'completed' AND i.purchased_at < app.day_start(p_as_of)
  ),
  opp AS (
    SELECT x.* FROM public.customer_rfm(p_as_of) x
     WHERE x.seller_id = v_seller AND EXISTS (SELECT 1 FROM public.customers cu WHERE cu.seller_id = x.seller_id AND cu.id = x.customer_id AND cu.consent_sms AND NOT cu.archived_for_marketing) AND NOT app.in_global_holdout(v_seller, x.customer_id) AND NOT app.is_fatigued(v_seller, x.customer_id, app.day_start(p_as_of)) AND x.segment = 'Opportunity'
  ),
  best AS (
    SELECT DISTINCT ON (o.customer_id) o.customer_id, o.segment, o.r_score, o.f_score, o.m_score,
           ru.antecedent_product_id, ru.consequent_product_id, ru.confidence, ru.lift, ru.support, ru.sample_size, ru.score,
           ru.p_value, ru.q_value, ru.lift_lo, ru.lift_hi,
           pr.sale_price, pr.cost_price, pr.name AS product_name, st.on_hand
    FROM opp o
    JOIN bought b ON b.customer_id = o.customer_id
    JOIN rules ru ON ru.antecedent_product_id = b.product_id
    JOIN public.products pr ON pr.seller_id = v_seller AND pr.id = ru.consequent_product_id AND pr.is_active
    JOIN stock st ON st.product_id = ru.consequent_product_id AND st.on_hand > 0      -- never suggest out-of-stock
    WHERE NOT EXISTS (SELECT 1 FROM bought b2 WHERE b2.customer_id = o.customer_id AND b2.product_id = ru.consequent_product_id)
    ORDER BY o.customer_id, ru.score DESC
  ),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, customer_id, product_id, engine, suggestion_type, title, description,
      reason_code, reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, b.customer_id, b.consequent_product_id, 'recommender',
      CASE WHEN e.np > 0 THEN 'cross_sell' ELSE 'no_action' END,
      CASE WHEN e.np > 0 THEN 'پیشنهاد مکمل: ' || b.product_name ELSE 'بدون اقدام' END,
      CASE WHEN e.np > 0 THEN 'مشتری کالای مرتبط را خریده و این کالا را ندارد؛ موجودی هست.'
           ELSE 'سود خالص مورد انتظار پیشنهاد مکمل مثبت نیست.' END,
      CASE WHEN e.np > 0 THEN 'affinity_rule' ELSE 'expected_net_profit_not_positive' END,
      jsonb_build_object('segment', b.segment, 'r_score', b.r_score, 'f_score', b.f_score, 'm_score', b.m_score,
        'rule', jsonb_build_object('antecedent_product_id', b.antecedent_product_id, 'consequent_product_id', b.consequent_product_id,
          'confidence', b.confidence, 'lift', b.lift, 'support', b.support, 'sample_size', b.sample_size,
          'p_value', b.p_value, 'q_value', b.q_value, 'lift_95', jsonb_build_array(b.lift_lo, b.lift_hi)),
        'unit_profit', b.sale_price - b.cost_price, 'on_hand', b.on_hand, 'message_cost', v_cost, 'uplift', v_upl_xs,
        'formula', 'min(confidence, uplift) x unit profit - message cost'),
      least(1, b.confidence), e.rev, v_cost, e.np, 'low',
      CASE WHEN e.np > 0 THEN 'sms' ELSE 'none' END, CASE WHEN e.np > 0 THEN 'encouraging' ELSE 'neutral' END, 'none',
      CASE WHEN e.np > 0 THEN 'approved' ELSE 'cancelled' END,
      CASE WHEN e.np > 0 THEN v_now END,
      CASE WHEN e.np > 0 THEN 'auto: low risk' ELSE 'no action: expected_net_profit_not_positive' END,
      format('cross_sell:%s:%s', b.customer_id, p_as_of), v_exp
    FROM best b
    -- a cross-sell message moves at most the measured message uplift, never more than the rule's confidence
    CROSS JOIN LATERAL (SELECT least(b.confidence, (v_upl_xs ->> 'used_uplift_pp')::numeric / 100) AS p) pp
    CROSS JOIN LATERAL (SELECT round(pp.p * b.sale_price, 0) AS rev,
                               round(pp.p * (b.sale_price - b.cost_price), 0) - v_cost AS np) e
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.customer_id = b.customer_id
                        AND o.suggestion_type = 'cross_sell' AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  -- ---- inventory engine: dashboard alerts (PDF §6) -----------------------------
  WITH inv AS (SELECT i.* FROM public.inventory_intelligence(p_as_of) i WHERE i.seller_id = v_seller AND (i.is_dead_stock OR i.needs_restock)),
  ins AS (
    INSERT INTO public.smart_suggestions (seller_id, product_id, engine, suggestion_type, title, description, reason_code,
      reason_metadata_json, confidence_score, expected_revenue, expected_cost, expected_net_profit, risk_level,
      recommended_channel, recommended_tone, recommended_incentive, status, approved_at, decision_note, idempotency_key, expires_at)
    SELECT v_seller, i.product_id, 'inventory',
      CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END,
      CASE WHEN i.needs_restock THEN 'تأمین موجودی: ' || i.product_name ELSE 'کالای راکد: ' || i.product_name END,
      CASE WHEN i.needs_restock THEN 'موجودی تا آستانه تأمین پایین آمده است؛ سفارش مجدد را بررسی کنید.'
           ELSE 'پیشنهاد: باندل با کالای پرفروش، بازبینی قیمت، معرفی به خریداران قبلی همان دسته، توقف سفارش مجدد. تخفیف گسترده فقط با تأیید و سود خالص افزایشی مثبت.' END,
      CASE WHEN i.needs_restock THEN 'restock_rule' ELSE 'dead_stock_rule' END,
      jsonb_build_object('on_hand', i.on_hand, 'velocity', i.velocity, 'days_of_cover', i.days_of_cover,
        'days_no_sale', i.days_no_sale, 'stock_value', i.evidence -> 'values' -> 'stock_value', 'rules', i.evidence -> 'rules',
        'thresholds', i.evidence -> 'thresholds'),
      1, 0, 0, 0,                                     -- alerts carry no message cost or claimed profit
      CASE WHEN i.needs_restock THEN 'low' ELSE 'medium' END, 'dashboard', 'neutral', 'none',
      CASE WHEN i.needs_restock THEN 'approved' ELSE 'pending_approval' END,
      CASE WHEN i.needs_restock THEN v_now END,
      CASE WHEN i.needs_restock THEN 'auto: dashboard alert' END,
      format('%s:%s:%s', CASE WHEN i.needs_restock THEN 'restock_alert' ELSE 'dead_stock_clearance' END, i.product_id, p_as_of), v_exp
    FROM inv i
    WHERE NOT EXISTS (SELECT 1 FROM public.smart_suggestions o WHERE o.seller_id = v_seller AND o.product_id = i.product_id
                        AND o.customer_id IS NULL AND o.status IN ('pending_approval', 'approved', 'scheduled'))
    ON CONFLICT (seller_id, idempotency_key) DO NOTHING
    RETURNING 1
  )
  SELECT count(*) INTO v_n FROM ins;
  v_new := v_new + v_n;

  RETURN jsonb_build_object('as_of', p_as_of, 'created', v_new, 'expired', v_expired,
    'uplift', jsonb_build_object('winback', v_upl_wb, 'reactivation', v_upl_re, 'cross_sell', v_upl_xs));
END
$function$;
CREATE OR REPLACE FUNCTION public.ml_score(p_model_key text, p_as_of date)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
DECLARE
  v_seller uuid := app.require_seller();
  v_spec   jsonb := app.ml_spec(p_model_key);
  v_kind   text;
  v_t0     timestamptz := clock_timestamp();
  m        public.ml_models%ROWTYPE;
  v_n      integer;
  v_psi    numeric;
  v_ms     integer;
BEGIN
  IF v_spec IS NULL THEN RAISE EXCEPTION 'unknown model %', p_model_key USING ERRCODE = '22023'; END IF;
  v_kind := v_spec ->> 'kind';
  SELECT * INTO m FROM public.ml_models WHERE seller_id = v_seller AND model_key = p_model_key AND status = 'champion';
  IF FOUND THEN
    -- 0072: the model's weights, means and spreads unpacked once (not read from JSON for every customer and feature),
    -- each customer's feature vector built once, and only (customer, feature, contribution) sorted
    WITH w AS (
      SELECT n.name, (m.coefficients -> 'weights' ->> n.name)::numeric AS wt, (m.features -> 'mean' ->> n.name)::numeric AS mu,
             nullif((m.features -> 'std' ->> n.name)::numeric, 0) AS sd
      FROM jsonb_array_elements_text(m.features -> 'names') AS n(name)
    ), f AS MATERIALIZED (
      SELECT r.customer_id,
             app.ml_feature_vector(r.recency_days, r.lifetime_orders, r.frequency, r.monetary, r.aov, r.ipi_days, r.return_rate,
                                   r.discount_ratio, r.net_profit, (r.evidence -> 'values' ->> 'avg_margin')::numeric) AS x
      FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ), contrib AS (
      SELECT f.customer_id, w.name, w.wt * (((f.x ->> w.name)::numeric - w.mu) / w.sd) AS c
      FROM f CROSS JOIN w
    ), ranked AS (
      -- 0072: the 3 largest contributions per customer in one pass (a lookup into all contributions per customer
      -- grew with customers x customers: 50k customers did not finish in 9 minutes)
      SELECT customer_id, name, c, row_number() OVER (PARTITION BY customer_id ORDER BY abs(c) DESC, name) AS rk FROM contrib
    ), agg AS (
      SELECT customer_id, (m.coefficients ->> 'intercept')::numeric + sum(coalesce(c, 0)) AS z,
             jsonb_agg(jsonb_build_object('feature', name, 'contribution', round(c, 4),
                                          'direction', CASE WHEN c > 0 THEN 'raises' ELSE 'lowers' END) ORDER BY abs(c) DESC, name)
               FILTER (WHERE rk <= 3) AS top
      FROM ranked GROUP BY customer_id
    )
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, m.id, m.version, 'model', a.customer_id, p_as_of, m.horizon_days,
           CASE WHEN v_kind = 'logistic' THEN round(1 / (1 + exp(-greatest(-30, least(30, a.z)))), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN round(greatest(0, (v_spec ->> 'scale')::numeric
                  * (exp(greatest(-30, least(20, a.z))) * coalesce((m.coefficients ->> 'smearing')::numeric, 1) - 1)), 2) END,
           jsonb_build_object('top_contributions', a.top, 'intercept', m.coefficients -> 'intercept', 'model_version', m.version,
                              'scale', CASE WHEN v_kind = 'logistic' THEN 'log-odds' ELSE 'log(1 + profit / 100,000)' END,
                              'validation_auc', m.metrics -> 'validation' -> 'model' -> 'auc',
                              'validation', m.metrics -> 'validation' -> 'model')
    FROM agg a
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
    -- PSI of today's scores vs the deciles of the champion's validation scores (10 bins of 10%)
    WITH s AS (SELECT coalesce(probability, predicted_value) AS v FROM public.ml_predictions
                WHERE seller_id = v_seller AND model_key = p_model_key AND as_of = p_as_of AND model_id = m.id),
    e AS (SELECT array_agg(x::numeric ORDER BY o) AS edges FROM jsonb_array_elements_text(m.score_deciles) WITH ORDINALITY AS t(x, o)),
    b AS (SELECT width_bucket(s.v, e.edges) AS bin, count(*)::numeric AS n FROM s, e GROUP BY 1),
    tot AS (SELECT sum(n) AS n FROM b)
    SELECT round(sum((a - 0.1) * ln(a / 0.1)), 4) INTO v_psi
    FROM (SELECT greatest(coalesce(b.n, 0) / nullif(tot.n, 0), 0.0001) AS a FROM generate_series(0, 9) g(bin)
          CROSS JOIN tot LEFT JOIN b ON b.bin = g.bin) z;
  ELSE
    INSERT INTO public.ml_predictions (seller_id, model_key, model_id, model_version, source, customer_id, as_of, horizon_days,
                                       probability, predicted_value, explanation)
    SELECT v_seller, p_model_key, NULL, 'rule:customer_rfm', 'rule_fallback', r.customer_id, p_as_of, (v_spec ->> 'horizon_days')::integer,
           CASE WHEN v_kind = 'logistic' THEN round(app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric), 5) END,
           CASE WHEN v_kind = 'linear_log' THEN app.ml_rule(p_model_key, r.churn_probability, r.ipi_days, r.aov, (r.evidence -> 'values' ->> 'avg_margin')::numeric) END,
           jsonb_build_object('reason', 'no champion model (too little data or no model beat the rule)',
                              'rule', v_spec ->> 'rule', 'recency_days', r.recency_days, 'ipi_days', r.ipi_days, 'aov', r.aov,
                              'avg_margin', r.evidence -> 'values' -> 'avg_margin')
    FROM public.customer_rfm(p_as_of) r WHERE r.seller_id = v_seller AND r.lifetime_orders > 0
    ON CONFLICT (seller_id, model_key, customer_id, as_of) DO NOTHING;
    GET DIAGNOSTICS v_n = ROW_COUNT;
  END IF;
  v_ms := round(extract(epoch FROM clock_timestamp() - v_t0) * 1000);
  INSERT INTO public.ml_runs (seller_id, model_key, run_type, as_of, model_id, duration_ms, rows, psi, drift_flag, detail)
  VALUES (v_seller, p_model_key, 'score', p_as_of, m.id, v_ms, v_n, v_psi, coalesce(v_psi >= 0.2, false),
          jsonb_build_object('source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END, 'model_version', m.version,
                             'psi_rule', 'PSI = Σ (a − e)·ln(a/e) over the deciles of the champion''s validation scores; ≥ 0.2 = drift'));
  RETURN jsonb_build_object('model_key', p_model_key, 'as_of', p_as_of, 'scored', v_n,
                            'source', CASE WHEN m.id IS NULL THEN 'rule_fallback' ELSE 'model' END,
                            'model_version', m.version, 'duration_ms', v_ms, 'psi', v_psi, 'drift', coalesce(v_psi >= 0.2, false));
END
$function$;
CREATE OR REPLACE FUNCTION app.referral_ineligibility(p_seller uuid, p_customer uuid, p_as_of date)
 RETURNS jsonb
 LANGUAGE sql
 STABLE
 SET search_path TO ''
AS $function$
  WITH p AS (SELECT * FROM public.referral_programs WHERE seller_id = p_seller),
  c AS (SELECT * FROM public.customers WHERE seller_id = p_seller AND id = p_customer),
  o AS (SELECT count(*) AS n FROM public.v_valid_invoices WHERE seller_id = p_seller AND customer_id = p_customer
          AND status = 'completed' AND purchased_at < app.day_start(p_as_of)),
  s AS (SELECT satisfaction_score FROM public.customer_rfm(p_as_of) WHERE customer_id = p_customer)
  SELECT coalesce(jsonb_agg(x) FILTER (WHERE x IS NOT NULL), '[]'::jsonb) FROM (
    SELECT CASE WHEN NOT EXISTS (SELECT 1 FROM c) THEN 'customer_not_found' END AS x
    UNION ALL SELECT CASE WHEN (SELECT erased_at FROM c) IS NOT NULL THEN 'erased' END
    UNION ALL SELECT CASE WHEN (SELECT n FROM o) < coalesce((SELECT min_referrer_orders FROM p), 2) THEN 'too_few_orders' END
    UNION ALL SELECT CASE WHEN coalesce((SELECT satisfaction_score FROM s), 0) < coalesce((SELECT min_satisfaction FROM p), 70) THEN 'satisfaction_below_threshold' END
    UNION ALL SELECT CASE WHEN EXISTS (SELECT 1 FROM public.customer_events e WHERE e.seller_id = p_seller AND e.customer_id = p_customer
                AND e.event_type = 'complained' AND e.occurred_at > app.day_start(p_as_of) - interval '90 days'
                AND coalesce((e.metadata ->> 'resolved')::boolean, false) = false) THEN 'unresolved_complaint' END
    UNION ALL SELECT CASE WHEN NOT coalesce((SELECT consent_sms FROM c), false) OR coalesce((SELECT archived_for_marketing FROM c), true)
                THEN 'opted_out_or_no_consent' END
    UNION ALL SELECT CASE WHEN EXISTS (SELECT 1 FROM public.referral_logs r WHERE r.seller_id = p_seller AND r.referrer_id = p_customer
                AND r.fraud_score >= coalesce((SELECT fraud_block_score FROM p), 80)) THEN 'fraud_flag' END
  ) z
$function$;
DROP FUNCTION IF EXISTS public.price_sensitivity_one(date, uuid);
DROP FUNCTION IF EXISTS app.price_sensitivity_for(date, uuid);
DROP FUNCTION IF EXISTS public.customer_rfm_one(date, uuid);
DROP FUNCTION IF EXISTS public.customer_rfm_fast(date);
DROP FUNCTION IF EXISTS app.rfm_snapshot_current(uuid, date);
DROP INDEX IF EXISTS public.idx_invoices_seller_updated_at;
