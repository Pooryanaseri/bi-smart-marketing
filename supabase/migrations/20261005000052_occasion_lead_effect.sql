-- =============================================================================
-- 20261005000052_occasion_lead_effect
-- When to start a campaign for an occasion? From last year's same occasion:
-- daily valid completed revenue (GR-08) in the three weeks before it and during
-- it, against the four weeks before that (baseline). For each week the
-- difference of daily means with a 95% interval (Welch); the suggested start is
-- the earliest week whose lower bound is above zero; none = no measurable rise
-- (then the calendar says so instead of inventing urgency - GR-05).
-- Reversible.
-- =============================================================================

-- +migrate Up

CREATE FUNCTION public.occasion_lead_effect(p_last_date date, p_last_end date DEFAULT NULL)
RETURNS jsonb
LANGUAGE sql
STABLE
SET search_path = ''
AS $$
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
$$;
REVOKE ALL ON FUNCTION public.occasion_lead_effect(date, date) FROM PUBLIC;
GRANT EXECUTE ON FUNCTION public.occasion_lead_effect(date, date) TO authenticated;

-- +migrate Down

DROP FUNCTION IF EXISTS public.occasion_lead_effect(date, date);
